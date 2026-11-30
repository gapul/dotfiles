#!/usr/bin/env bun
// map-chat (https://map.gapul.net): a map and a chat on one page, with Claude Code or Codex
// running headless on this machine behind it.
//
// Each chat turn spawns `claude -p` or `codex exec` with three MCP servers: the maps MCP
// (:2324), the Dawarich MCP (own location history), and "mapui", served by this process at
// /ui-mcp/<run token>. mapui's tools (show_places, show_route, ...) are how the agent draws on
// the page: every call is pushed to the browser over server-sent events. The agent's own
// session id is kept so the next turn resumes the same conversation.
//
// Access: the page lets anyone who reaches it drive an agent on this machine, so it answers
// only the homeserver's Caddy (Authelia in front, Remote-User required) and loopback. The
// agents get no shell or file tools from here: Claude runs with --tools limited to web
// search/fetch, Codex with a read-only sandbox.
//
// State (sessions, their chat log and map layers) lives in ~/.local/state/map-chat as JSON.
import { randomBytes, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const PORT = Number.parseInt(process.env.MAP_CHAT_PORT ?? "2325", 10);
const CADDY_ADDR = process.env.MAP_CHAT_CADDY_ADDR ?? "100.127.129.31";
const MAPS_MCP = process.env.MAP_CHAT_MAPS_MCP ?? "http://127.0.0.1:2324/mcp";
const STATE = process.env.MAP_CHAT_STATE ?? join(homedir(), ".local/state/map-chat");
const CLAUDE = process.env.MAP_CHAT_CLAUDE ?? join(homedir(), ".local/bin/claude");
const CODEX = process.env.MAP_CHAT_CODEX ?? "codex";
const APPLE_KEY_PATH = process.env.APPLE_MAPS_KEY_PATH ?? join(homedir(), ".config/apple-maps/AuthKey.p8");
const APPLE_TEAM_ID = process.env.APPLE_MAPS_TEAM_ID ?? "";
const APPLE_KEY_ID = process.env.APPLE_MAPS_KEY_ID ?? "";
const RUN_TIMEOUT_MS = 15 * 60 * 1000;
const MAX_RUNS = 3;
const PAGE_PATH = join(import.meta.dir, "index.html");

const SESSIONS_DIR = join(STATE, "sessions");
const WORK_DIR = join(STATE, "work"); // empty cwd for the agents: no project CLAUDE.md / AGENTS.md
const RUN_DIR = join(STATE, "run");
for (const d of [SESSIONS_DIR, WORK_DIR, RUN_DIR]) mkdirSync(d, { recursive: true, mode: 0o700 });
for (const f of readdirSync(RUN_DIR)) rmSync(join(RUN_DIR, f), { force: true }); // stale MCP configs

type Json = any;
type Provider = "claude" | "codex";

// What the page replays on (re)connect. Streaming deltas are not stored, only finished items.
type LogItem =
  | { kind: "user"; text: string; at: number }
  | { kind: "assistant"; text: string; at: number }
  | { kind: "tool"; id: string; name: string; input: Json; status: "running" | "done" | "error"; summary?: string; at: number }
  | { kind: "error"; text: string; at: number }
  | { kind: "done"; at: number; info?: string };

type Layer = {
  id: string;
  type: "places" | "route" | "area";
  title: string;
  data: Json;
  at: number;
};

type Session = {
  id: string;
  title: string;
  provider: Provider;
  model: string | null;
  agentSession: string | null;
  createdAt: number;
  updatedAt: number;
  log: LogItem[];
  layers: Layer[];
  focus: Json | null;
  view: Json | null; // last view the page reported (center, zoom, bounds, pin)
};

type Live = {
  subscribers: Set<ReadableStreamDefaultController<Uint8Array>>;
  proc: ReturnType<typeof Bun.spawn> | null;
  token: string | null;
  partial: string; // assistant text being streamed
};

const sessions = new Map<string, Session>();
const live = new Map<string, Live>();
const tokens = new Map<string, string>(); // run token -> session id

for (const f of readdirSync(SESSIONS_DIR)) {
  if (!f.endsWith(".json")) continue;
  try {
    const s: Session = JSON.parse(readFileSync(join(SESSIONS_DIR, f), "utf8"));
    sessions.set(s.id, s);
  } catch (e) {
    console.error(`skipping ${f}: ${e}`);
  }
}

function liveOf(id: string): Live {
  let l = live.get(id);
  if (!l) {
    l = { subscribers: new Set(), proc: null, token: null, partial: "" };
    live.set(id, l);
  }
  return l;
}

function save(s: Session): void {
  s.updatedAt = Date.now();
  const p = join(SESSIONS_DIR, `${s.id}.json`);
  writeFileSync(`${p}.tmp`, JSON.stringify(s), { mode: 0o600 });
  renameSync(`${p}.tmp`, p);
}

const enc = new TextEncoder();
function emit(id: string, ev: Json): void {
  const chunk = enc.encode(`data: ${JSON.stringify(ev)}\n\n`);
  for (const c of liveOf(id).subscribers) {
    try {
      c.enqueue(chunk);
    } catch {
      liveOf(id).subscribers.delete(c);
    }
  }
}

function push(s: Session, item: LogItem): void {
  s.log.push(item);
  emit(s.id, { type: "log", item });
}

function running(id: string): boolean {
  return liveOf(id).proc !== null;
}

function meta(s: Session): Json {
  return {
    id: s.id,
    title: s.title,
    provider: s.provider,
    model: s.model,
    createdAt: s.createdAt,
    updatedAt: s.updatedAt,
    running: running(s.id),
  };
}

// --- Apple Maps directions (road geometry for show_route) ------------------------------------

let appleToken: { value: string; until: number } | null = null;

function b64url(buf: ArrayBuffer | Uint8Array | string): string {
  const b = typeof buf === "string" ? Buffer.from(buf) : Buffer.from(buf as ArrayBuffer);
  return b.toString("base64").replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
}

async function appleAccessToken(): Promise<string> {
  if (appleToken && appleToken.until > Date.now() + 60_000) return appleToken.value;
  if (!APPLE_TEAM_ID || !APPLE_KEY_ID || !existsSync(APPLE_KEY_PATH)) throw new Error("Apple Maps key not configured");
  const pem = readFileSync(APPLE_KEY_PATH, "utf8");
  const der = Buffer.from(pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), "base64");
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: "ES256", kid: APPLE_KEY_ID, typ: "JWT" }));
  const body = b64url(JSON.stringify({ iss: APPLE_TEAM_ID, iat: now, exp: now + 1800 }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, enc.encode(`${head}.${body}`));
  const jwt = `${head}.${body}.${b64url(sig)}`;
  const r = await fetch("https://maps-api.apple.com/v1/token", { headers: { Authorization: `Bearer ${jwt}` } });
  if (!r.ok) throw new Error(`Apple token ${r.status}`);
  const j: Json = await r.json();
  appleToken = { value: j.accessToken, until: Date.now() + (j.expiresInSeconds ?? 1800) * 1000 };
  return appleToken.value;
}

const APPLE_MODE: Record<string, string> = { walking: "Walking", driving: "Automobile", cycling: "Cycling" };

// One leg's polyline as [lon, lat] (GeoJSON order) plus distance and duration.
async function appleLeg(a: Json, b: Json, mode: string): Promise<{ coords: number[][]; m: number; s: number }> {
  const q = new URLSearchParams({
    origin: `${a.lat},${a.lon}`,
    destination: `${b.lat},${b.lon}`,
    transportType: APPLE_MODE[mode],
    lang: "ja-JP",
  });
  const r = await fetch(`https://maps-api.apple.com/v1/directions?${q}`, {
    headers: { Authorization: `Bearer ${await appleAccessToken()}` },
  });
  if (!r.ok) throw new Error(`Apple directions ${r.status}`);
  const res: Json = await r.json();
  const route = (res.routes ?? [])[0];
  if (!route) throw new Error("no route");
  const steps: Json[] = res.steps ?? [];
  const paths: Json[][] = res.stepPaths ?? [];
  const coords: number[][] = [];
  for (const i of route.stepIndexes ?? []) {
    for (const c of paths[steps[i]?.stepPathIndex] ?? []) coords.push([c.longitude, c.latitude]);
  }
  return { coords, m: route.distanceMeters ?? 0, s: route.durationSeconds ?? 0 };
}

// --- mapui MCP (the agent's handle on the page) ----------------------------------------------

const num = { type: "number" };
const point = {
  type: "object",
  properties: { lat: num, lon: num, name: { type: "string" } },
  required: ["lat", "lon"],
};

const UI_TOOLS = [
  {
    name: "show_places",
    description:
      "Put numbered markers on the user's map, as one layer. Use for every place you mention " +
      "(shops, stations, spots) so the user sees them. Markers are numbered 1.. in the given " +
      "order; refer to them by number in your answer. The map zooms to fit unless fit=false.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string", description: "Layer title, e.g. 清澄白河のカフェ" },
        places: {
          type: "array",
          items: {
            type: "object",
            properties: {
              name: { type: "string" },
              lat: num,
              lon: num,
              note: { type: "string", description: "One short line: rating, hours, why it is listed" },
              url: { type: "string" },
            },
            required: ["name", "lat", "lon"],
          },
        },
        fit: { type: "boolean" },
      },
      required: ["title", "places"],
    },
  },
  {
    name: "show_route",
    description:
      "Draw a route on the user's map. mode walking/driving/cycling: road geometry is fetched " +
      "from Apple Maps between consecutive points (max 8 points), and the distance and time come " +
      "back. mode transit or line: straight segments through the points in order (give every " +
      "station / transfer point with its name). Returns the drawn layer's summary.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        mode: { type: "string", enum: ["walking", "driving", "cycling", "transit", "line"] },
        points: { type: "array", items: point, minItems: 2 },
        fit: { type: "boolean" },
      },
      required: ["title", "mode", "points"],
    },
  },
  {
    name: "show_area",
    description: "Draw a circle (e.g. a walking radius or a search area) on the user's map.",
    inputSchema: {
      type: "object",
      properties: { title: { type: "string" }, lat: num, lon: num, radius_m: num, fit: { type: "boolean" } },
      required: ["title", "lat", "lon", "radius_m"],
    },
  },
  {
    name: "focus_map",
    description: "Move the user's map to a point (zoom 3-19, default 15).",
    inputSchema: {
      type: "object",
      properties: { lat: num, lon: num, zoom: num },
      required: ["lat", "lon"],
    },
  },
  {
    name: "clear_map",
    description: "Remove every layer you drew. Use when the topic changes completely.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "get_map_view",
    description:
      "What the user is looking at right now: map center, zoom, visible bounds, the pin they " +
      "dropped (if any) and the layers currently drawn.",
    inputSchema: { type: "object", properties: {} },
  },
];

function addLayer(s: Session, type: Layer["type"], title: string, data: Json, fit: boolean): Layer {
  const layer: Layer = { id: randomUUID().slice(0, 8), type, title: String(title || type), data, at: Date.now() };
  s.layers.push(layer);
  emit(s.id, { type: "layer", layer, fit });
  return layer;
}

function okPoint(p: Json): boolean {
  return p && Number.isFinite(Number(p.lat)) && Number.isFinite(Number(p.lon));
}

async function uiTool(s: Session, name: string, a: Json): Promise<string> {
  const fit = a.fit !== false;
  if (name === "show_places") {
    const places = (Array.isArray(a.places) ? a.places : []).filter(okPoint).map((p: Json, i: number) => ({
      n: i + 1,
      name: String(p.name ?? ""),
      lat: Number(p.lat),
      lon: Number(p.lon),
      note: p.note ? String(p.note) : undefined,
      url: p.url ? String(p.url) : undefined,
    }));
    if (!places.length) throw new Error("places is empty or has no valid lat/lon");
    const l = addLayer(s, "places", a.title, { places }, fit);
    return `shown ${places.length} places as layer ${l.id} (${l.title})`;
  }
  if (name === "show_route") {
    const pts = (Array.isArray(a.points) ? a.points : []).filter(okPoint).map((p: Json) => ({
      lat: Number(p.lat),
      lon: Number(p.lon),
      name: p.name ? String(p.name) : undefined,
    }));
    if (pts.length < 2) throw new Error("need at least 2 points with lat/lon");
    const mode = String(a.mode ?? "line");
    let coords: number[][] = pts.map((p: Json) => [p.lon, p.lat]);
    let summary = "";
    if (APPLE_MODE[mode]) {
      if (pts.length > 8) throw new Error("at most 8 points for road routes");
      try {
        const legs = await Promise.all(pts.slice(1).map((b: Json, i: number) => appleLeg(pts[i], b, mode)));
        coords = legs.flatMap((l) => l.coords);
        const m = legs.reduce((t, l) => t + l.m, 0);
        const sec = legs.reduce((t, l) => t + l.s, 0);
        summary = `${(m / 1000).toFixed(2)} km, ${Math.round(sec / 60)} min (Apple Maps)`;
      } catch (e) {
        summary = `road geometry unavailable (${(e as Error).message}); drew straight lines`;
      }
    }
    const l = addLayer(s, "route", a.title, { mode, points: pts, coords, summary }, fit);
    return `drew route layer ${l.id} (${l.title})${summary ? `: ${summary}` : ""}`;
  }
  if (name === "show_area") {
    if (!okPoint(a) || !(Number(a.radius_m) > 0)) throw new Error("lat, lon and a positive radius_m are required");
    const l = addLayer(s, "area", a.title, { lat: Number(a.lat), lon: Number(a.lon), radius_m: Number(a.radius_m) }, fit);
    return `drew area layer ${l.id}`;
  }
  if (name === "focus_map") {
    if (!okPoint(a)) throw new Error("lat and lon are required");
    s.focus = { lat: Number(a.lat), lon: Number(a.lon), zoom: Math.min(19, Math.max(3, Number(a.zoom) || 15)) };
    emit(s.id, { type: "focus", focus: s.focus });
    return "ok";
  }
  if (name === "clear_map") {
    s.layers = [];
    emit(s.id, { type: "clear" });
    return "cleared";
  }
  if (name === "get_map_view") {
    return JSON.stringify({
      view: s.view,
      layers: s.layers.map((l) => ({ id: l.id, type: l.type, title: l.title })),
    });
  }
  throw new Error(`unknown tool ${name}`);
}

async function uiMcp(sessionId: string, msg: Json): Promise<Json> {
  const { method, id, params } = msg ?? {};
  if (id === undefined || id === null) return null; // notification
  const s = sessions.get(sessionId);
  if (!s) return { jsonrpc: "2.0", id, error: { code: -32000, message: "session gone" } };
  if (method === "initialize") {
    return {
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: params?.protocolVersion ?? "2025-06-18",
        capabilities: { tools: {} },
        serverInfo: { name: "mapui", version: "1.0" },
        instructions: "Draws on the map the user is looking at next to this chat.",
      },
    };
  }
  if (method === "ping") return { jsonrpc: "2.0", id, result: {} };
  if (method === "tools/list") return { jsonrpc: "2.0", id, result: { tools: UI_TOOLS } };
  if (method === "tools/call") {
    try {
      const text = await uiTool(s, String(params?.name), params?.arguments ?? {});
      save(s);
      return { jsonrpc: "2.0", id, result: { content: [{ type: "text", text }] } };
    } catch (e) {
      return { jsonrpc: "2.0", id, result: { content: [{ type: "text", text: String((e as Error).message) }], isError: true } };
    }
  }
  return { jsonrpc: "2.0", id, error: { code: -32601, message: `unknown method ${method}` } };
}

// --- running the agents ----------------------------------------------------------------------

const SYSTEM_PROMPT = `あなたは「地図付きチャット」の裏側で動くエージェントです。ユーザーはこのチャットの横に地図を開いて見ています。
- 場所・経路を調べるときは maps MCP(と、本人の行動履歴なら dawarich MCP)を使ってください。
- 回答で触れる場所は、必ず mapui の show_places で地図に出してください。マーカーは番号付きなので、本文では「①」のように番号で参照します。経路は show_route、範囲は show_area で描きます。話題が変わったら clear_map で消してから描きます。
- ユーザーのメッセージ冒頭の [地図] 行は、ユーザーが今見ている地図の中心・範囲・落としたピンです。「ここ」「この辺」はピン(なければ地図の中心)を指します。より新しい状態が要るときは get_map_view を呼びます。
- 答えは日本語で、結論から簡潔に書きます。地図に出したものは本文で全部を繰り返さず、要点と番号だけにします。出典(サイト名と日付)を添えます。
- このマシンのファイルやシェルには触れません。調べ物と地図の操作だけをします。`;

function claudeDawarich(): Json | null {
  // The Dawarich MCP and its bearer token are registered once in the user-scope Claude config;
  // reuse that entry instead of keeping a second copy of the token.
  try {
    const cfg = JSON.parse(readFileSync(join(process.env.CLAUDE_CONFIG_DIR ?? join(homedir(), ".claude"), ".claude.json"), "utf8"));
    const d = cfg?.mcpServers?.dawarich;
    return d?.url ? d : null;
  } catch {
    return null;
  }
}

function contextLine(ctx: Json): string {
  if (!ctx || typeof ctx !== "object") return "";
  const f = (v: Json) => (Number.isFinite(Number(v)) ? Number(v).toFixed(5) : "?");
  const parts: string[] = [];
  if (ctx.center) parts.push(`中心 ${f(ctx.center.lat)},${f(ctx.center.lon)} zoom ${Number(ctx.zoom ?? 0).toFixed(1)}`);
  if (ctx.bounds) parts.push(`範囲 南西 ${f(ctx.bounds.s)},${f(ctx.bounds.w)} 〜 北東 ${f(ctx.bounds.n)},${f(ctx.bounds.e)}`);
  if (ctx.pin) parts.push(`ピン ${f(ctx.pin.lat)},${f(ctx.pin.lon)}`);
  if (ctx.here) parts.push(`端末の現在地 ${f(ctx.here.lat)},${f(ctx.here.lon)}`);
  return parts.length ? `[地図] ${parts.join(" / ")}\n\n` : "";
}

function summarize(content: Json): string {
  let text = "";
  if (typeof content === "string") text = content;
  else if (Array.isArray(content)) text = content.map((c) => (c?.type === "text" ? c.text : c?.type ? `[${c.type}]` : "")).join(" ");
  else if (content) text = JSON.stringify(content);
  return text.length > 400 ? `${text.slice(0, 400)}…` : text;
}

function finishTool(s: Session, id: string, status: "done" | "error", summary: string): void {
  const t = s.log.findLast((i) => i.kind === "tool" && i.id === id) as Extract<LogItem, { kind: "tool" }> | undefined;
  if (!t) return;
  t.status = status;
  t.summary = summary;
  emit(s.id, { type: "tool_update", id, status, summary });
}

function onClaude(s: Session, l: Live, e: Json): void {
  if (e.type === "system" && e.subtype === "init" && e.session_id) {
    s.agentSession = e.session_id;
  } else if (e.type === "stream_event") {
    const ev = e.event;
    if (ev?.type === "content_block_delta" && ev.delta?.type === "text_delta") {
      l.partial += ev.delta.text;
      emit(s.id, { type: "delta", text: ev.delta.text });
    }
  } else if (e.type === "assistant") {
    for (const c of e.message?.content ?? []) {
      if (c.type === "text" && c.text) {
        l.partial = "";
        push(s, { kind: "assistant", text: c.text, at: Date.now() });
      } else if (c.type === "tool_use") {
        push(s, { kind: "tool", id: c.id, name: c.name, input: c.input, status: "running", at: Date.now() });
      }
    }
  } else if (e.type === "user") {
    for (const c of e.message?.content ?? []) {
      if (c.type === "tool_result") finishTool(s, c.tool_use_id, c.is_error ? "error" : "done", summarize(c.content));
    }
  } else if (e.type === "result") {
    if (e.is_error || e.subtype !== "success") push(s, { kind: "error", text: summarize(e.result ?? e.subtype), at: Date.now() });
    const cost = typeof e.total_cost_usd === "number" ? `$${e.total_cost_usd.toFixed(3)}` : "";
    const sec = e.duration_ms ? `${Math.round(e.duration_ms / 1000)}s` : "";
    push(s, { kind: "done", at: Date.now(), info: [sec, cost].filter(Boolean).join(" · ") });
  }
}

function onCodex(s: Session, _l: Live, e: Json): void {
  const it = e.item;
  if (e.type === "thread.started" && e.thread_id) {
    s.agentSession = e.thread_id;
  } else if (e.type === "item.started" && it?.type === "mcp_tool_call") {
    push(s, { kind: "tool", id: it.id, name: `mcp__${it.server}__${it.tool}`, input: it.arguments, status: "running", at: Date.now() });
  } else if (e.type === "item.started" && it?.type === "web_search") {
    push(s, { kind: "tool", id: it.id, name: "web_search", input: { query: it.query }, status: "running", at: Date.now() });
  } else if (e.type === "item.completed" && it) {
    if (it.type === "agent_message" && it.text) push(s, { kind: "assistant", text: it.text, at: Date.now() });
    else if (it.type === "mcp_tool_call") finishTool(s, it.id, it.error ? "error" : "done", summarize(it.error ?? it.result?.content));
    else if (it.type === "web_search") finishTool(s, it.id, "done", String(it.query ?? ""));
    else if (it.type === "error") push(s, { kind: "error", text: String(it.message ?? "error"), at: Date.now() });
  } else if (e.type === "turn.completed") {
    const u = e.usage ?? {};
    push(s, { kind: "done", at: Date.now(), info: u.input_tokens ? `in ${u.input_tokens} / out ${u.output_tokens} tok` : "" });
  } else if (e.type === "turn.failed" || e.type === "error") {
    push(s, { kind: "error", text: String(e.error?.message ?? e.message ?? "codex failed"), at: Date.now() });
  }
}

function toml(v: string): string {
  return JSON.stringify(v); // a JSON string is a valid TOML basic string
}

function startRun(s: Session, prompt: string): void {
  const l = liveOf(s.id);
  const token = randomBytes(18).toString("base64url");
  tokens.set(token, s.id);
  l.token = token;
  l.partial = "";
  const uiUrl = `http://127.0.0.1:${PORT}/ui-mcp/${token}`;
  const dawarich = claudeDawarich();
  let argv: string[];
  let stdin: string;
  const env: Record<string, string> = { ...(process.env as Record<string, string>) };
  let cfgPath: string | null = null;

  if (s.provider === "claude") {
    const servers: Json = { maps: { type: "http", url: MAPS_MCP }, mapui: { type: "http", url: uiUrl } };
    if (dawarich) servers.dawarich = dawarich;
    cfgPath = join(RUN_DIR, `${token}.json`);
    writeFileSync(cfgPath, JSON.stringify({ mcpServers: servers }), { mode: 0o600 });
    argv = [
      CLAUDE,
      "-p",
      "--output-format",
      "stream-json",
      "--verbose",
      "--include-partial-messages",
      "--mcp-config",
      cfgPath,
      "--strict-mcp-config",
      "--tools",
      "WebSearch,WebFetch",
      "--allowedTools",
      "mcp__maps,mcp__mapui,mcp__dawarich,WebSearch,WebFetch",
      "--append-system-prompt",
      SYSTEM_PROMPT,
      ...(s.model ? ["--model", s.model] : []),
      ...(s.agentSession ? ["--resume", s.agentSession] : []),
    ];
    stdin = prompt;
  } else {
    const c = (k: string, v: string) => ["-c", `${k}=${v}`];
    const approve = (n: string) => c(`mcp_servers.${n}.default_tools_approval_mode`, toml("approve"));
    const cfg = [
      ...c("sandbox_mode", toml("read-only")),
      ...c("approval_policy", toml("never")),
      ...c("web_search", toml("live")),
      ...c("mcp_servers.maps.url", toml(MAPS_MCP)),
      ...approve("maps"),
      ...c("mcp_servers.mapui.url", toml(uiUrl)),
      ...approve("mapui"),
    ];
    const auth = dawarich?.headers?.Authorization;
    if (typeof auth === "string" && auth.startsWith("Bearer ")) {
      env.MAP_CHAT_DAWARICH_TOKEN = auth.slice(7);
      cfg.push(
        ...c("mcp_servers.dawarich.url", toml(dawarich.url)),
        ...c("mcp_servers.dawarich.bearer_token_env_var", toml("MAP_CHAT_DAWARICH_TOKEN")),
        ...approve("dawarich"),
      );
    }
    if (s.model) cfg.push(...c("model", toml(s.model)));
    argv = s.agentSession
      ? [CODEX, "exec", "resume", "--json", "--skip-git-repo-check", ...cfg, s.agentSession, "-"]
      : [CODEX, "exec", "--json", "--skip-git-repo-check", ...cfg, "-"];
    // codex exec has no system-prompt flag; the first turn carries the instructions.
    stdin = s.agentSession ? prompt : `${SYSTEM_PROMPT}\n\n---\n\n${prompt}`;
  }

  const proc = Bun.spawn(argv, { cwd: WORK_DIR, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  l.proc = proc;
  proc.stdin.write(stdin);
  proc.stdin.end();
  emit(s.id, { type: "status", running: true });
  const timer = setTimeout(() => proc.kill(), RUN_TIMEOUT_MS);
  const handler = s.provider === "claude" ? onClaude : onCodex;

  (async () => {
    let stderr = "";
    const errPump = (async () => {
      for await (const chunk of proc.stderr as ReadableStream<Uint8Array>) stderr = (stderr + new TextDecoder().decode(chunk)).slice(-4000);
    })();
    let buf = "";
    const dec = new TextDecoder();
    let sawDone = false;
    for await (const chunk of proc.stdout as ReadableStream<Uint8Array>) {
      buf += dec.decode(chunk, { stream: true });
      let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line.startsWith("{")) continue;
        try {
          const e = JSON.parse(line);
          handler(s, l, e);
          if (e.type === "result" || e.type === "turn.completed") sawDone = true;
        } catch (err) {
          console.error(`bad line from ${s.provider}: ${err}`);
        }
      }
    }
    await errPump;
    const code = await proc.exited;
    clearTimeout(timer);
    if (!sawDone) {
      if (l.partial) push(s, { kind: "assistant", text: l.partial, at: Date.now() });
      const tail = stderr.trim().split("\n").slice(-6).join("\n");
      push(s, { kind: "error", text: code === 0 ? "応答が途中で終わりました" : `終了コード ${code}${tail ? `\n${tail}` : ""}`, at: Date.now() });
      push(s, { kind: "done", at: Date.now() });
    }
    for (const it of s.log) if (it.kind === "tool" && it.status === "running") it.status = "error";
    l.proc = null;
    l.partial = "";
    tokens.delete(token);
    l.token = null;
    if (cfgPath) rmSync(cfgPath, { force: true });
    save(s);
    emit(s.id, { type: "status", running: false });
  })().catch((e) => console.error(`run ${s.id}: ${(e as Error).stack ?? e}`));
}

// --- HTTP ------------------------------------------------------------------------------------

function json(data: Json, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json" } });
}

async function body(req: Request): Promise<Json> {
  try {
    return await req.json();
  } catch {
    return {};
  }
}

function sse(s: Session): Response {
  const l = liveOf(s.id);
  let ctrl: ReadableStreamDefaultController<Uint8Array>;
  let ping: ReturnType<typeof setInterval>;
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      ctrl = c;
      l.subscribers.add(c);
      const snap = { type: "snapshot", session: meta(s), log: s.log, layers: s.layers, focus: s.focus, partial: l.partial };
      c.enqueue(enc.encode(`retry: 3000\ndata: ${JSON.stringify(snap)}\n\n`));
      ping = setInterval(() => {
        try {
          c.enqueue(enc.encode(": ping\n\n"));
        } catch {
          clearInterval(ping);
        }
      }, 20_000);
    },
    cancel() {
      clearInterval(ping);
      l.subscribers.delete(ctrl);
    },
  });
  return new Response(stream, {
    headers: { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", "X-Accel-Buffering": "no" },
  });
}

async function api(req: Request, path: string[]): Promise<Response> {
  const m = req.method;
  if (path.length === 1 && m === "GET") {
    return json([...sessions.values()].sort((a, b) => b.updatedAt - a.updatedAt).map(meta));
  }
  if (path.length === 1 && m === "POST") {
    const b = await body(req);
    const provider: Provider = b.provider === "codex" ? "codex" : "claude";
    const model = typeof b.model === "string" && /^[\w.:-]{1,64}$/.test(b.model) ? b.model : null;
    const now = Date.now();
    const s: Session = {
      id: randomUUID(),
      title: "新しいチャット",
      provider,
      model,
      agentSession: null,
      createdAt: now,
      updatedAt: now,
      log: [],
      layers: [],
      focus: null,
      view: null,
    };
    sessions.set(s.id, s);
    save(s);
    return json(meta(s), 201);
  }
  const s = sessions.get(path[1]);
  if (!s) return json({ error: "no such session" }, 404);
  const action = path[2] ?? "";
  if (action === "" && m === "DELETE") {
    liveOf(s.id).proc?.kill();
    sessions.delete(s.id);
    live.delete(s.id);
    rmSync(join(SESSIONS_DIR, `${s.id}.json`), { force: true });
    return json({ ok: true });
  }
  if (action === "events" && m === "GET") return sse(s);
  if (action === "messages" && m === "POST") {
    const b = await body(req);
    const text = String(b.text ?? "").trim();
    if (!text) return json({ error: "empty" }, 400);
    if (text.length > 8000) return json({ error: "too long" }, 400);
    if (running(s.id)) return json({ error: "busy" }, 409);
    const busy = [...live.values()].filter((x) => x.proc).length;
    if (busy >= MAX_RUNS) return json({ error: "too many running chats" }, 429);
    if (b.context) s.view = b.context;
    if (!s.log.some((i) => i.kind === "user")) s.title = text.replace(/\s+/g, " ").slice(0, 40);
    push(s, { kind: "user", text, at: Date.now() });
    save(s);
    startRun(s, contextLine(b.context) + text);
    return json({ ok: true }, 202);
  }
  if (action === "stop" && m === "POST") {
    liveOf(s.id).proc?.kill();
    return json({ ok: true });
  }
  if (action === "view" && m === "POST") {
    s.view = await body(req);
    return json({ ok: true });
  }
  if (action === "layers" && m === "DELETE") {
    const id = path[3];
    s.layers = id ? s.layers.filter((l) => l.id !== id) : [];
    save(s);
    emit(s.id, id ? { type: "remove", id } : { type: "clear" });
    return json({ ok: true });
  }
  return json({ error: "not found" }, 404);
}

Bun.serve({
  hostname: "0.0.0.0",
  port: PORT,
  idleTimeout: 0, // SSE streams and long tool calls
  async fetch(req, server) {
    const url = new URL(req.url);
    const ip = server.requestIP(req)?.address.replace(/^::ffff:/, "") ?? "";
    const loopback = ip === "127.0.0.1" || ip === "::1";
    if (url.pathname === "/health") return new Response("ok\n");
    // The agent's mapui endpoint: loopback only, and only while its run is alive.
    const ui = url.pathname.match(/^\/ui-mcp\/([\w-]+)$/);
    if (ui) {
      const sid = tokens.get(ui[1]);
      if (!loopback || !sid) return new Response(null, { status: 404 });
      if (req.method === "GET") return new Response(null, { status: 405 }); // no server stream
      if (req.method === "DELETE") return new Response(null, { status: 200 });
      const msg = await body(req);
      const reply = Array.isArray(msg) ? (await Promise.all(msg.map((x) => uiMcp(sid, x)))).filter(Boolean) : await uiMcp(sid, msg);
      if (!reply || (Array.isArray(reply) && !reply.length)) return new Response(null, { status: 202 });
      return json(reply);
    }
    if (!loopback && !(ip === CADDY_ADDR && req.headers.get("Remote-User"))) {
      console.error(`refused ${ip} ${req.method} ${url.pathname}`);
      return new Response("forbidden\n", { status: 403 });
    }
    if (url.pathname === "/" && req.method === "GET") {
      return new Response(Bun.file(PAGE_PATH), {
        headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-cache" },
      });
    }
    const parts = url.pathname.split("/").filter(Boolean);
    if (parts[0] === "api" && parts[1] === "sessions") {
      try {
        return await api(req, parts.slice(1));
      } catch (e) {
        console.error(`${req.method} ${url.pathname}: ${(e as Error).stack ?? e}`);
        return json({ error: "internal error" }, 500);
      }
    }
    return new Response("not found\n", { status: 404 });
  },
});

console.error(`map-chat listening on :${PORT} (state ${STATE})`);
