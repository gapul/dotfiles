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
// Messages can carry photos: they go to Claude as image blocks (stream-json input) and to Codex
// as --image files, and a photo's EXIF location (read in the browser) joins the map context.
// Routes are drawn as layers and also shown as a card in the chat: road routes carry Apple
// Maps' turn-by-turn steps and alternatives, transit routes come from Transitous with each
// line's real geometry, colour and stops (show_transit) or from legs the agent assembled.
//
// State (sessions, their chat log, map layers and photos) lives in ~/.local/state/map-chat.
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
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
const IMAGES_DIR = join(STATE, "images");
const PROXY_DIR = join(STATE, "imgcache"); // remote pictures fetched for the page, by URL hash
const SAVED_FILE = join(STATE, "saved.json"); // places the user starred, shared by every chat
const CAL_ADDED_FILE = join(STATE, "calendar-added.json"); // events this page wrote to the calendar
// The home CalDAV server (Radicale). Its login is the sops pair radicale/username and radicale/password,
// placed under ~/.config/radicale by hosts/macmini.nix.
const DAV_URL = (process.env.MAP_CHAT_DAV_URL ?? "https://dav.gapul.net").replace(/\/$/, "");
const DAV_CRED_DIR = process.env.MAP_CHAT_DAV_CREDS ?? join(homedir(), ".config/radicale");
// Speech to text on this machine (sherpa-onnx: Parakeet ja, Cohere for English). The script comes
// from the store (MAP_CHAT_ASR) so it does not depend on the state of ~/.dotfiles.
const ASR_SCRIPT = process.env.MAP_CHAT_ASR ?? join(homedir(), ".local/share/ai-stack/asr.py");
const ASR_PY = process.env.MAP_CHAT_ASR_PY ?? join(homedir(), ".local/share/venvs/asr-venv/bin/python");
// Street-level photos: Panoramax (open, no key) and Mapillary (Meta; client token in this file, optional).
// Both are fetched here and shown through /api/img, so the browser never talks to either.
const MAPILLARY_TOKEN_FILE = process.env.MAP_CHAT_MAPILLARY_TOKEN ?? join(homedir(), ".config/mapillary/token");
const PROXY_MAX_BYTES = 8 * 1024 * 1024;
const TRANSITOUS = "https://api.transitous.org/api/v5/plan";
const MAX_IMAGES = 4;
const MAX_IMAGE_BYTES = 6 * 1024 * 1024;
const WORK_DIR = join(STATE, "work"); // empty cwd for the agents: no project CLAUDE.md / AGENTS.md
const RUN_DIR = join(STATE, "run");
for (const d of [SESSIONS_DIR, IMAGES_DIR, PROXY_DIR, WORK_DIR, RUN_DIR]) mkdirSync(d, { recursive: true, mode: 0o700 });
for (const f of readdirSync(RUN_DIR)) rmSync(join(RUN_DIR, f), { force: true }); // stale MCP configs

type Json = any;
type Provider = "claude" | "codex";

// What the page replays on (re)connect. Streaming deltas are not stored, only finished items.
type LogItem =
  | { kind: "user"; text: string; images?: string[]; at: number }
  | { kind: "card"; layer: string; at: number }
  // Pictures in the chat: remote ones by URL (shown through /api/img), tool output saved under images/.
  | { kind: "suggest"; items: string[]; at: number } // follow-up questions offered as chips
  | { kind: "street"; lat: number; lon: number; name?: string; items: Json[]; at: number } // street photos the agent looked at
  // Calendar events the agent proposed. Nothing is written until the user adds one on the page.
  | { kind: "events"; id: string; items: CalEvent[]; at: number }
  // A question for the user: the page turns its input box into choices / fields until it is answered.
  | { kind: "ask"; id: string; question: string; options?: { label: string; description?: string }[]; multi?: boolean; fields?: AskField[]; other?: boolean; at: number }
  // A change to a plan already on the map, shown with what it does (stops swapped, minutes moved,
  // arrival times) and applied only when the user accepts it.
  | { kind: "planchange"; id: string; plan: string; title: string; summary?: string; next: Json; diff: Json; status: "pending" | "applied" | "dismissed"; at: number }
  | { kind: "media"; title?: string; items: { url?: string; id?: string; caption?: string; source?: string }[]; at: number }
  | { kind: "assistant"; text: string; at: number }
  | { kind: "tool"; id: string; name: string; input: Json; status: "running" | "done" | "error"; summary?: string; at: number }
  | { kind: "error"; text: string; at: number }
  | { kind: "done"; at: number; info?: string };

type AskField = { name: string; label: string; type: "text" | "number" | "date" | "time" | "place"; placeholder?: string; value?: string };
type CalEvent = { title: string; start: string; end?: string; all_day?: boolean; location?: string; lat?: number; lon?: number; notes?: string; url?: string; calendar?: string };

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
  lang?: "ja" | "en"; // the page language of the last message (server-made messages use it)
  reply?: "ja" | "en"; // the language the last message was written in; the agent answers in it
  pinned?: boolean; // kept at the top of the chat list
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
    if (closeInterrupted(s)) save(s);
  } catch (e) {
    console.error(`skipping ${f}: ${e}`);
  }
}

// A turn that never finished (the server stopped mid-run): its running tools become failed and
// the turn gets an "interrupted" note, so the page does not show it as still in progress.
function closeInterrupted(s: Session): boolean {
  const lastUser = s.log.findLastIndex((i) => i.kind === "user");
  if (lastUser < 0 || s.log.slice(lastUser).some((i) => i.kind === "done")) return false;
  for (const it of s.log) if (it.kind === "tool" && it.status === "running") it.status = "error";
  const at = Date.now();
  s.log.push({ kind: "error", text: s.lang === "en" ? "Interrupted: the server restarted during this answer." : "サーバーの再起動で、この返答は途中で止まりました。", at });
  s.log.push({ kind: "done", at });
  return true;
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
  // The model sometimes writes its answer, calls suggest_followups, then writes the same answer
  // again: keep one copy per turn.
  if (item.kind === "assistant") {
    const turn = s.log.slice(s.log.findLastIndex((i) => i.kind === "user") + 1);
    if (turn.some((i) => i.kind === "assistant" && i.text.trim() === item.text.trim())) return;
  }
  s.log.push(item);
  emit(s.id, { type: "log", item });
}

function running(id: string): boolean {
  return liveOf(id).proc !== null;
}

function meta(s: Session): Json {
  // For the chat list: the newest answer as a one-line preview, and what the chat drew (its icon).
  const last = s.log.findLast((i) => i.kind === "assistant") as Json;
  const preview = last ? String(last.text).replace(/[#*_`>|\[\]]/g, "").replace(/\(https?:[^)]*\)/g, "").replace(/\s+/g, " ").trim().slice(0, 90) : "";
  const kind = s.layers.some((l) => l.data?.itinerary) ? "plan" : s.layers.some((l) => l.type === "route") ? "route" : s.layers.some((l) => l.type === "places") ? "places" : "chat";
  return {
    id: s.id,
    title: s.title,
    provider: s.provider,
    model: s.model,
    createdAt: s.createdAt,
    updatedAt: s.updatedAt,
    running: running(s.id),
    pinned: !!s.pinned,
    preview,
    kind,
    turns: s.log.filter((i) => i.kind === "user").length,
  };
}
// Words from a chat around a search hit, for the list ("...清澄白河のカフェ...").
function searchHit(s: Session, q: string): string | null {
  const ql = q.toLowerCase();
  if (s.title.toLowerCase().includes(ql)) return "";
  for (const it of s.log) {
    if (it.kind !== "user" && it.kind !== "assistant") continue;
    const t = String(it.text).replace(/\s+/g, " ");
    const k = t.toLowerCase().indexOf(ql);
    if (k >= 0) return (k > 20 ? "…" : "") + t.slice(Math.max(0, k - 20), k + q.length + 50);
  }
  return null;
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

type Pt = { lat: number; lon: number; name?: string; name_en?: string };
type Step = { text: string; m: number; coords: number[][] };
type Leg = {
  mode: string; // walking / driving / cycling / WALK / SUBWAY / RAIL / BUS / ...
  line?: string;
  line_en?: string;
  color?: string;
  headsign?: string;
  headsign_en?: string;
  platform?: string;
  platform_to?: string; // arrival platform
  code?: string; // the line's short code (E, T, G, JC, ...), drawn in the line badge
  exit?: string; // the exit to take at `to`
  cars?: string; // train length, e.g. 8両
  car_for?: Record<string, string>; // cars nearest the stairs / escalator / elevator at `to`
  congestion?: number; // 0 (seats free) .. 3 (very crowded), JR East app forecast
  stop_count?: number; // stops ridden, when the tool gave a count but not the names
  from: Pt;
  to: Pt;
  depart?: string;
  arrive?: string;
  minutes?: number;
  m?: number;
  stops?: Pt[];
  steps?: Step[];
  coords: number[][]; // [lon, lat], GeoJSON order
};
type RouteOption = {
  label?: string;
  minutes?: number;
  m?: number;
  transfers?: number;
  depart?: string;
  arrive?: string;
  fare?: number; // IC
  fare_cash?: number;
  commuter_pass?: Record<string, number>; // 定期代: one_month / three_months / six_months
  legs: Leg[];
};

// Apple directions between two points: up to three routes, each with its polyline ([lon, lat])
// and the turn-by-turn steps that have an instruction.
async function appleDirections(a: Pt, b: Pt, mode: string, alternatives: boolean): Promise<Leg[]> {
  const q = new URLSearchParams({
    origin: `${a.lat},${a.lon}`,
    destination: `${b.lat},${b.lon}`,
    transportType: APPLE_MODE[mode],
    lang: "ja-JP",
    requestsAlternateRoutes: String(alternatives),
  });
  const r = await fetch(`https://maps-api.apple.com/v1/directions?${q}`, {
    headers: { Authorization: `Bearer ${await appleAccessToken()}` },
  });
  if (!r.ok) throw new Error(`Apple directions ${r.status}`);
  const res: Json = await r.json();
  const steps: Json[] = res.steps ?? [];
  const paths: Json[][] = res.stepPaths ?? [];
  const routes: Json[] = (res.routes ?? []).slice(0, alternatives ? 3 : 1);
  if (!routes.length) throw new Error("no route");
  return routes.map((route) => {
    const coords: number[][] = [];
    const out: Step[] = [];
    for (const i of route.stepIndexes ?? []) {
      const st = steps[i] ?? {};
      const c = (paths[st.stepPathIndex] ?? []).map((p: Json) => [p.longitude, p.latitude]);
      coords.push(...c);
      if (st.instructions) out.push({ text: st.instructions, m: st.distanceMeters ?? 0, coords: c });
    }
    return {
      mode,
      line: route.name,
      from: a,
      to: b,
      minutes: Math.round((route.durationSeconds ?? 0) / 60),
      m: route.distanceMeters ?? 0,
      steps: out,
      coords,
    };
  });
}

// Google's encoded polyline (Transitous uses precision 6 or 7) → [lon, lat].
function decodePolyline(str: string, precision = 6): number[][] {
  const f = 10 ** precision;
  const out: number[][] = [];
  let i = 0;
  let lat = 0;
  let lon = 0;
  while (i < str.length) {
    const d: number[] = [];
    for (let k = 0; k < 2; k++) {
      let r = 0;
      let sh = 0;
      let b: number;
      do {
        b = str.charCodeAt(i++) - 63;
        r |= (b & 31) << sh;
        sh += 5;
      } while (b >= 32 && i < str.length);
      d.push(r & 1 ? ~(r >> 1) : r >> 1);
    }
    lat += d[0];
    lon += d[1];
    out.push([lon / f, lat / f]);
  }
  return out;
}

function pt(p: Json): Pt {
  return { lat: Number(p.lat), lon: Number(p.lon), ...(p.name ? { name: String(p.name) } : {}) };
}

function optionText(o: RouteOption, i: number): string {
  const legs = o.legs
    .filter((l) => l.mode !== "WALK")
    .map((l) => `${l.line ?? l.mode}${l.from.name ? ` ${l.from.name}` : ""}→${l.to.name ?? ""}`)
    .join(" / ");
  const t = o.depart ? ` ${jst(o.depart)}→${jst(o.arrive)}` : "";
  const d = o.m ? ` ${(o.m / 1000).toFixed(1)}km` : "";
  return `#${i} ${o.minutes ?? "?"}分${d}${t}${o.transfers != null ? ` 乗換${o.transfers}` : ""}${legs ? ` ${legs}` : ""}`;
}

function jst(iso?: string): string {
  if (!iso) return "?";
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? iso : d.toLocaleTimeString("ja-JP", { timeZone: "Asia/Tokyo", hour: "2-digit", minute: "2-digit" });
}

// Transitous names in Japan carry a romanised copy: "門前仲町 Monzen-nakacho",
// "東京メトロ東西線 Tokyo Metro Tōzai Line". Keep the Japanese part.
function jaName(v: Json): string | undefined {
  if (!v) return undefined;
  const t = String(v).trim();
  const latin = /^[\x00-\x7f\u00c0-\u024f\u1e00-\u1eff]*$/;
  const strip = (x: string) =>
    x
      .split(/\s+/)
      .filter((w) => w && !latin.test(w))
      .join(" ");
  const out = strip(t.replace(/\(([^)]*)\)/g, (_, inner: string) => (strip(inner) ? `(${strip(inner)})` : "")));
  return out || t;
}

// The romanised part of the same names, for the English page: "門前仲町 Monzen-nakacho" →
// "Monzen-nakacho", "(普通 Local) 中野 Nakano" → "(Local) Nakano". Undefined when there is none.
function enName(v: Json): string | undefined {
  if (!v) return undefined;
  const latin = /^[\x00-\x7f\u00c0-\u024f\u1e00-\u1eff]*$/;
  const keep = (x: string) =>
    x
      .split(/\s+/)
      .filter((w) => w && latin.test(w))
      .join(" ");
  const out = keep(String(v).trim().replace(/\(([^)]*)\)/g, (_, inner: string) => (keep(inner) ? `(${keep(inner)})` : "")));
  return /[A-Za-z]/.test(out) ? out : undefined;
}

async function transitousOptions(a: Json): Promise<RouteOption[]> {
  const from = pt(a.from);
  const to = pt(a.to);
  const q = new URLSearchParams({ fromPlace: `${from.lat},${from.lon}`, toPlace: `${to.lat},${to.lon}` });
  if (a.time_iso) {
    q.set("time", String(a.time_iso));
    q.set("arriveBy", String(Boolean(a.arrive_by)));
  }
  const r = await fetch(`${TRANSITOUS}?${q}`, { headers: { "User-Agent": "map-chat (personal)" } });
  if (!r.ok) throw new Error(`Transitous ${r.status}`);
  const res: Json = await r.json();
  const place = (p: Json, fallback: Pt): Pt => {
    const edge = p?.name === "START" || p?.name === "END";
    const name = edge ? fallback.name : jaName(p?.name);
    const en = edge ? fallback.name_en : enName(p?.name);
    return { lat: Number(p?.lat ?? fallback.lat), lon: Number(p?.lon ?? fallback.lon), ...(name ? { name } : {}), ...(en ? { name_en: en } : {}) };
  };
  return (res.itineraries ?? []).slice(0, 4).map((it: Json) => {
    const legs: Leg[] = (it.legs ?? []).map((l: Json, i: number, all: Json[]) => {
      const g = l.legGeometry;
      const coords = g?.points ? decodePolyline(g.points, g.precision ?? 6) : [];
      const f = place(l.from, i === 0 ? from : { lat: l.from?.lat, lon: l.from?.lon });
      const t = place(l.to, i === all.length - 1 ? to : { lat: l.to?.lat, lon: l.to?.lon });
      return {
        mode: String(l.mode),
        ...(l.mode !== "WALK"
          ? {
              line: jaName(l.routeLongName) || l.routeShortName || l.displayName,
              line_en: enName(l.routeLongName) || l.routeShortName || undefined,
              headsign: jaName(l.headsign),
              headsign_en: enName(l.headsign),
              color: l.routeColor ? `#${l.routeColor}` : undefined,
              platform: l.from?.track ?? l.from?.scheduledTrack,
              platform_to: l.to?.track ?? l.to?.scheduledTrack,
              code: shortCode(l.routeShortName),
            }
          : {}),
        from: f,
        to: t,
        depart: l.startTime,
        arrive: l.endTime,
        minutes: Math.round((l.duration ?? 0) / 60),
        m: l.distance,
        stops: (l.intermediateStops ?? []).map((p: Json) => ({ name: jaName(p.name), name_en: enName(p.name), lat: p.lat, lon: p.lon })),
        coords: coords.length ? coords : [
          [f.lon, f.lat],
          [t.lon, t.lat],
        ],
      };
    });
    return {
      minutes: Math.round((it.duration ?? 0) / 60),
      transfers: it.transfers,
      depart: it.startTime,
      arrive: it.endTime,
      legs,
    };
  });
}

// A time the agent wrote, either ISO 8601 or a bare HH:MM (taken as today, JST) → epoch ms.
function timeMs(t?: string): number {
  if (!t) return Number.NaN;
  const m = t.match(/^(\d{1,2}):(\d{2})$/);
  if (!m) return Date.parse(t);
  const today = new Date(Date.now() + 9 * 3600_000).toISOString().slice(0, 10);
  return Date.parse(`${today}T${m[1].padStart(2, "0")}:${m[2]}:00+09:00`);
}

// The core of a Japanese line name, for matching against Transitous: 東京メトロ東西線 → 東西,
// JR中央線快速 → 中央, 都営大江戸線 → 大江戸.
function lineCore(name: string): string {
  // A bus route: the system number in brackets is what matches (都営バス [東４３] → 東43).
  const bus = name.match(/[\[［(（]([^\]］)）]+)[\]］)）]/);
  if (bus) return fold(bus[1]).replace(/\s+/g, "");
  return fold(
    name
      .replace(/^(東京メトロ|都営地下鉄|都営|ＪＲ|JR|東急|京王|小田急|西武|東武|京急|京成|相鉄|りんかい線|東京臨海高速鉄道)/, "")
      .replace(/(線|ライン|本線).*$/, "")
      // English names: Tokyo Metro Tozai Line → tozai, JR Chuo Rapid Line → chuo
      .replace(/^(tokyo metro|toei|jr( east| central| west)?|tokyu|keio|odakyu|seibu|tobu|keikyu|keisei|sotetsu)\s+/i, "")
      .replace(/\s+(line|main line|rapid|local|express)\b.*$/i, ""),
  ).trim();
}
// Case- and accent-insensitive form for matching (Tōzai = Tozai = tozai).
function fold(x: string): string {
  // NFKC first so full-width digits and letters (東４３) match their ASCII forms.
  return x.normalize("NFKC").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
}

// Borrow a leg's real track geometry, stops and colour from Transitous: plan the same
// station-to-station trip and take the first transit leg running on the same line.
type Snap = Pick<Leg, "coords" | "stops" | "color" | "line_en" | "code"> & { from?: Pt; to?: Pt };

// "2番線" / "2" / "Platform 2" → "2": the card adds the word itself.
function platformOf(v: Json): string | undefined {
  if (v == null || v === "") return undefined;
  const x = String(v).normalize("NFKC").replace(/番線|番のりば|のりば|platform|track/gi, "").trim();
  return x ? x.slice(0, 12) : undefined;
}

// A line code worth drawing in a badge: short and Latin (E, T, G, JC, JY), not a full name.
function shortCode(v: Json): string | undefined {
  const x = typeof v === "string" ? v.trim() : "";
  return /^[A-Za-z]{1,3}\d{0,2}$/.test(x) ? x.toUpperCase() : undefined;
}

// Planned at the leg's own time first; a line may not run then (before the first train), so
// fall back to planning for now.
// The system number of a bus route: 都営バス [東４３], 都営バス 東43, 東43 → 東43; 都02乙 → 都02乙.
function busNumber(v?: string): string | undefined {
  if (!v) return undefined;
  const x = v.normalize("NFKC");
  const m = x.match(/[\[(]([^\])]+)[\])]/) ?? x.match(/([\u3040-\u30ff\u4e00-\u9fffA-Za-z]{1,3}\d{1,3}[\u3040-\u30ff\u4e00-\u9fff]?)(?!.*\d)/);
  return m ? m[1].trim() : undefined;
}

// Track geometry and walking paths do not change with the time of day, so retimes reuse them.
const snapCache = new Map<string, Promise<Snap | null>>();
const walkCache = new Map<string, Promise<Leg[]>>();
function cached<T>(m: Map<string, Promise<T>>, k: string, f: () => Promise<T>): Promise<T> {
  if (!m.has(k)) {
    if (m.size > 500) m.clear();
    m.set(k, f().catch((e) => { m.delete(k); throw e; }));
  }
  return m.get(k) as Promise<T>;
}
const ptKey = (p: Pt) => `${p.lat.toFixed(4)},${p.lon.toFixed(4)}`;

async function snapLeg(leg: Leg): Promise<Snap | null> {
  // A miss is remembered (retimes stay fast), but not one caused by a server being unreachable.
  return cached(snapCache, `${leg.mode}|${leg.line ?? ""}|${leg.code ?? ""}|${ptKey(leg.from)}|${ptKey(leg.to)}`, () => snapLegFresh(leg)).catch(() => null);
}

async function snapLegFresh(leg: Leg): Promise<Snap | null> {
  // Buses match by their system number (東43), whether it came in the line name or as the code.
  const busNo = leg.mode === "BUS" ? busNumber(leg.line) ?? busNumber(leg.code) : undefined;
  const core = busNo ? fold(busNo).replace(/\s+/g, "") : leg.line ? lineCore(leg.line) : "";
  if (!core) return null;
  const at = timeMs(leg.depart);
  return (
    (Number.isFinite(at) && (await snapLegAt(leg, core, at))) ||
    (await snapLegAt(leg, core, Number.NaN)) ||
    (await snapByTrip(leg, core, at)) ||
    (await snapByOsm(leg, core).then((r) => {
      if (r === undefined) throw new Error("no Overpass server answered");
      return r;
    }))
  );
}

// Lines Transitous has no track for (JR in Tokyo): the line's route relation in OpenStreetMap,
// followed along its ways from the station nearest our boarding point to the one nearest our
// alighting point (shortest path over the relation's ways, clipped to the area of the trip).
// Public Overpass servers come and go (overpass-api.de times out from here at times): try in turn.
const OVERPASS = (process.env.MAP_CHAT_OVERPASS ?? "https://maps.mail.ru/osm/tools/overpass/api/interpreter,https://overpass.private.coffee/api/interpreter,https://overpass-api.de/api/interpreter").split(",");
async function overpass(q: string): Promise<Json | null> {
  for (const u of OVERPASS) {
    try {
      const r = await fetch(u, { method: "POST", body: new URLSearchParams({ data: q }), headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(25000) });
      if (r.ok) return (await r.json()) as Json;
    } catch {
      // next server
    }
  }
  return null;
}
// Null: OSM has no usable track for this leg. Undefined: no Overpass server answered (try again later).
async function snapByOsm(leg: Leg, core: string): Promise<Snap | null | undefined> {
  const { from, to } = leg;
  const pad = 0.012;
  const S = Math.min(from.lat, to.lat) - pad, N = Math.max(from.lat, to.lat) + pad;
  const W = Math.min(from.lon, to.lon) - pad, E = Math.max(from.lon, to.lon) + pad;
  const kind = leg.mode === "BUS" ? "bus" : leg.mode === "TRAM" ? "tram" : "train|subway|light_rail|monorail|tram";
  const q = `[out:json][timeout:20];rel(around:600,${from.lat},${from.lon})[type=route][route~"^(${kind})$"]->.a;` +
    `rel(around:600,${to.lat},${to.lon})[type=route][route~"^(${kind})$"]->.b;` +
    // Only the line itself (by name or ref), so the answer stays small and quick.
    `rel.a.b[~"^(name|ref|name:en|name:ja)$"~"${core.replace(/[\\^$.|?*+()[\]{}"]/g, "\\$&")}",i]->.r;.r out body;way(r.r);out geom(${S},${W},${N},${E});`;
  try {
    const res = await overpass(q);
    if (!res) return undefined;
    const els: Json[] = res.elements ?? [];
    const rels = els.filter((e) => e.type === "relation" && fold([e.tags?.name, e.tags?.ref, e.tags?.["name:en"], e.tags?.["name:ja"]].filter(Boolean).join(" ")).replace(/\s+/g, "").includes(core));
    if (!rels.length) return null;
    const wayIds = new Set(rels.flatMap((e) => (e.members ?? []).filter((m: Json) => m.type === "way" && !/platform|stop/.test(m.role ?? "")).map((m: Json) => m.ref)));
    // A graph over the ways' points; nodes are joined where ways share a point.
    const key = (c: number[]) => `${c[0].toFixed(6)},${c[1].toFixed(6)}`;
    const pts = new Map<string, number[]>(), adj = new Map<string, { k: string; d: number }[]>();
    const m2 = (a: number[], b: number[]) => Math.hypot((b[0] - a[0]) * Math.cos((a[1] * Math.PI) / 180), b[1] - a[1]) * 111320;
    for (const w of els) {
      if (w.type !== "way" || !wayIds.has(w.id) || !Array.isArray(w.geometry)) continue;
      const g: number[][] = w.geometry.filter((x: Json) => x && Number.isFinite(x.lat)).map((x: Json) => [x.lon, x.lat]);
      for (let i = 0; i < g.length; i++) {
        const k = key(g[i]);
        pts.set(k, g[i]);
        if (!adj.has(k)) adj.set(k, []);
        if (i) { const p = key(g[i - 1]), d = m2(g[i - 1], g[i]); adj.get(k)!.push({ k: p, d }); adj.get(p)!.push({ k, d }); }
      }
    }
    if (pts.size < 2) return null;
    const nearest = (p: Pt) => { let best = "", bd = Infinity; for (const [k, c] of pts) { const d = m2(c, [p.lon, p.lat]); if (d < bd) { bd = d; best = k; } } return { k: best, d: bd }; };
    const a = nearest(from), b = nearest(to);
    if (a.d > 600 || b.d > 600 || a.k === b.k) return null;
    // Dijkstra (the graph is a few thousand points at most).
    const dist = new Map<string, number>([[a.k, 0]]), prev = new Map<string, string>(), done = new Set<string>();
    const open = [a.k];
    while (open.length) {
      let bi = 0;
      for (let i = 1; i < open.length; i++) if (dist.get(open[i])! < dist.get(open[bi])!) bi = i;
      const u = open.splice(bi, 1)[0];
      if (u === b.k) break;
      if (done.has(u)) continue;
      done.add(u);
      for (const e of adj.get(u) ?? []) {
        const nd = dist.get(u)! + e.d;
        if (nd < (dist.get(e.k) ?? Infinity)) { dist.set(e.k, nd); prev.set(e.k, u); open.push(e.k); }
      }
    }
    if (!dist.has(b.k)) return null;
    const path: number[][] = [];
    for (let k: string | undefined = b.k; k; k = prev.get(k)) path.unshift(pts.get(k)!);
    // A path far longer than the trip means the graph had a hole and went around the loop.
    if ((dist.get(b.k) ?? 0) > m2([from.lon, from.lat], [to.lon, to.lat]) * 3 + 2000) return null;
    return { coords: path, stops: [] };
  } catch {
    return null;
  }
}

// A Transitous leg (or whole trip) cut to our boarding and alighting stations. Null when it does
// not actually pass near both, or runs the other way.
function cutLeg(leg: Leg, l: Json, strict = false): Snap | null {
  const g = l.legGeometry;
  if (!g?.points) return null;
  const all = decodePolyline(g.points, g.precision ?? 6);
  // The agent's station coordinates are often a street address or an exit away; use the stop the
  // train really calls at (within ~500 m), both for the station dots and for where the line is cut.
  const calls: Json[] = [l.from, ...(l.intermediateStops ?? []), l.to].filter((p: Json) => p && Number.isFinite(p.lat));
  const station = (p: Pt): Pt | undefined => {
    const c = calls.reduce((best: Json, q: Json) => {
      const dd = (q.lat - p.lat) ** 2 + (q.lon - p.lon) ** 2;
      return !best || dd < best.dd ? { q, dd } : best;
    }, null);
    return c && c.dd < 0.005 ** 2 ? { ...p, lat: c.q.lat, lon: c.q.lon, name_en: p.name_en ?? enName(c.q.name) } : undefined;
  };
  const from = station(leg.from);
  const to = station(leg.to);
  const near = (p: Pt) =>
    all.reduce(
      (best, c, i) => {
        const d = (c[0] - p.lon) ** 2 + (c[1] - p.lat) ** 2;
        return d < best.d ? { i, d } : best;
      },
      { i: 0, d: Number.POSITIVE_INFINITY },
    );
  const a = near(from ?? leg.from);
  const b = near(to ?? leg.to);
  // ~0.005 deg is about 500 m: the train has to really call at (or next to) both stations.
  if (strict && (a.d > 0.005 ** 2 || b.d > 0.005 ** 2 || b.i <= a.i)) return null;
  const [i0, i1] = [a.i, b.i].sort((x, y) => x - y);
  const coords = all.slice(i0, i1 + 1);
  if (coords.length < 2) return null;
  const inside = (p: Json) => {
    const k = near({ lat: p.lat, lon: p.lon }).i;
    return k > i0 && k < i1;
  };
  return {
    coords,
    stops: (l.intermediateStops ?? []).filter(inside).map((p: Json) => ({ name: jaName(p.name), name_en: enName(p.name), lat: p.lat, lon: p.lon })),
    line_en: enName(l.routeLongName) || l.routeShortName || undefined,
    code: shortCode(l.routeShortName),
    color: l.routeColor ? `#${l.routeColor}` : undefined,
    from,
    to,
  };
}

// For hops the planner never offers (one stop on a line that a faster one shadows, e.g. 大江戸線
// 本郷三丁目→春日 next to the 丸ノ内線): find a departure of the line at the boarding station, take
// that train's whole trip, and cut it to our two stations.
const TRANSITOUS_API = "https://api.transitous.org/api";
async function snapByTrip(leg: Leg, core: string, at: number): Promise<Snap | null> {
  const ua = { headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(8000) };
  try {
    const d = 0.0025; // about 250 m around the boarding station
    const r = await fetch(`${TRANSITOUS_API}/v1/map/stops?min=${leg.from.lat - d},${leg.from.lon - d}&max=${leg.from.lat + d},${leg.from.lon + d}`, ua);
    if (!r.ok) return null;
    const stops = (await r.json()) as Json[];
    const when = new Date(Number.isFinite(at) ? at : Date.now()).toISOString();
    const tried = new Set<string>();
    for (const st of stops.slice(0, 12)) {
      const q = new URLSearchParams({ stopId: String(st.stopId), n: "12", time: when });
      const sr = await fetch(`${TRANSITOUS_API}/v5/stoptimes?${q}`, ua);
      if (!sr.ok) continue;
      for (const t of ((await sr.json()) as Json).stopTimes ?? []) {
        const names = fold([t.routeLongName, t.routeShortName, t.displayName].filter(Boolean).join(" "));
        if (!names.includes(core) || tried.has(t.tripId) || tried.size >= 6) continue;
        tried.add(t.tripId);
        const tr = await fetch(`${TRANSITOUS_API}/v5/trip?tripId=${encodeURIComponent(t.tripId)}`, ua);
        if (!tr.ok) continue;
        for (const l of ((await tr.json()) as Json).legs ?? []) {
          const cut = cutLeg(leg, l, true);
          if (cut) return cut;
        }
      }
    }
  } catch {
    // keep the straight line
  }
  return null;
}

async function snapLegAt(leg: Leg, core: string, at: number): Promise<Snap | null> {
  const q = new URLSearchParams({ fromPlace: `${leg.from.lat},${leg.from.lon}`, toPlace: `${leg.to.lat},${leg.to.lon}` });
  if (Number.isFinite(at)) q.set("time", new Date(at).toISOString());
  try {
    const r = await fetch(`${TRANSITOUS}?${q}`, { headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(8000) });
    if (!r.ok) return null;
    const res: Json = await r.json();
    for (const it of res.itineraries ?? []) {
      for (const l of it.legs ?? []) {
        if (l.mode === "WALK") continue;
        const names = fold([l.routeLongName, l.routeShortName, l.displayName].filter(Boolean).join(" "));
        if (!names.includes(core)) continue;
        const g = l.legGeometry;
        if (!g?.points) continue;
        // Strict: the planner may board the same line at a neighbouring station (walk to 森下, ride
        // from there); cutting that leg "nearest" to our station starts the line a station away.
        const cut = cutLeg(leg, l, true);
        if (cut) return cut;
      }
    }
  } catch {
    // keep the straight line
  }
  return null;
}

// Make a route one continuous line: each leg starts where the previous one ended (a transfer or a
// station exit inside the building is a short straight piece), and the first and last legs reach
// the origin and destination. Pieces longer than ~800 m are left as gaps; they mean bad data.
function stitch(o: RouteOption, from?: Pt, to?: Pt): RouteOption {
  const legs = o.legs ?? [];
  const m = (a: number[], b: number[]) => Math.hypot((b[0] - a[0]) * Math.cos((a[1] * Math.PI) / 180), b[1] - a[1]) * 111320;
  const soft = (l: Leg) => ["WALK", "BICYCLE", "walking", "cycling", "driving", "line"].includes(String(l.mode));
  for (let i = 1; i < legs.length; i++) {
    const p = legs[i - 1].coords, c = legs[i].coords;
    if (!p?.length || !c?.length) continue;
    const a = p[p.length - 1], b = c[0], d = m(a, b);
    if (d < 5 || d > 800) continue;
    if (soft(legs[i - 1]) && !soft(legs[i])) p.push(b); // walk up to where the train leaves
    else c.unshift(a);
  }
  const f = legs[0]?.coords, l = legs[legs.length - 1]?.coords;
  const o0 = from ?? legs[0]?.from, o1 = to ?? legs[legs.length - 1]?.to;
  if (f?.length && o0 && Number.isFinite(o0.lat) && soft(legs[0])) { const d = m([o0.lon, o0.lat], f[0]); if (d > 5 && d < 800) f.unshift([o0.lon, o0.lat]); }
  if (l?.length && o1 && Number.isFinite(o1.lat) && soft(legs[legs.length - 1])) { const d = m(l[l.length - 1], [o1.lon, o1.lat]); if (d > 5 && d < 800) l.push([o1.lon, o1.lat]); }
  return o;
}

// Legs the agent assembled itself (e.g. from jre_route): walking legs get Apple's footpath,
// transit legs borrow their track from Transitous when the line matches, the rest is a line
// through their stops.
async function assembledOption(raw: Json[]): Promise<RouteOption> {
  const legs: Leg[] = await Promise.all(
    raw.map(async (l: Json) => {
      let from = pt(l.from);
      let to = pt(l.to);
      const stops = (Array.isArray(l.stops) ? l.stops : []).filter(okPoint).map(pt);
      // navi_route says train / bus / bicycle / walk; jre_route and Transitous use GTFS-ish names.
      const raw = String(l.mode ?? "RAIL").toUpperCase();
      const mode = ({ TRAIN: "RAIL", BIKE: "BICYCLE", CYCLE: "BICYCLE", CYCLING: "BICYCLE", WALKING: "WALK" } as Record<string, string>)[raw] ?? raw;
      let coords = [from, ...stops, to].map((p) => [p.lon, p.lat]);
      let steps: Step[] | undefined;
      let walkMin: number | undefined;
      let m: number | undefined;
      let color = typeof l.color === "string" && /^#?[0-9a-fA-F]{6}$/.test(l.color) ? `#${l.color.replace("#", "")}` : undefined;
      let snappedStops: Pt[] | undefined;
      let lineEn: string | undefined;
      let snapCode: string | undefined;
      if (mode === "WALK" || mode === "BICYCLE") {
        try {
          const how = mode === "WALK" ? "walking" : "cycling";
          const [w] = await cached(walkCache, `${how}|${ptKey(from)}|${ptKey(to)}`, () => appleDirections(from, to, how, false));
          coords = w.coords.length ? w.coords : coords;
          steps = w.steps;
          m = w.m;
          walkMin = w.minutes;
        } catch {
          // keep the straight line
        }
      } else {
        const snap = await snapLeg({ mode, line: l.line ? String(l.line) : undefined, code: l.code ? String(l.code) : undefined, from, to, depart: l.depart ? String(l.depart) : undefined, coords });
        if (snap) {
          coords = snap.coords;
          lineEn = snap.line_en;
          snapCode = snap.code;
          color ??= snap.color;
          if (!stops.length) snappedStops = snap.stops;
          if (snap.from) from = snap.from;
          if (snap.to) to = snap.to;
        }
      }
      return {
        mode,
        line: l.line ? String(l.line) : undefined,
        line_en: lineEn,
        color,
        headsign: l.headsign ? String(l.headsign) : undefined,
        platform: platformOf(l.platform),
        platform_to: platformOf(l.platform_to ?? l.arrival_platform),
        code: shortCode(l.code) ?? snapCode,
        exit: l.exit ? String(l.exit).slice(0, 40) : undefined,
        cars: l.cars ? String(l.cars).slice(0, 10) : undefined,
        car_for:
          l.car_for && typeof l.car_for === "object"
            ? Object.fromEntries(
                Object.entries(l.car_for as Record<string, Json>)
                  .filter(([k, v]) => ["stairs", "escalator", "elevator"].includes(k) && v != null)
                  .map(([k, v]) => [k, String(v).slice(0, 20)]),
              )
            : undefined,
        congestion: l.congestion != null && Number.isFinite(Number(l.congestion)) ? Math.max(0, Math.min(3, Math.round(Number(l.congestion)))) : undefined,
        stop_count: Number(l.stop_count) > 0 ? Math.round(Number(l.stop_count)) : undefined,
        from,
        to,
        depart: l.depart ? String(l.depart) : undefined,
        arrive: l.arrive ? String(l.arrive) : undefined,
        minutes: Number.isFinite(Number(l.minutes)) && l.minutes != null ? Number(l.minutes) : walkMin,
        m,
        stops: snappedStops ?? stops,
        steps,
        coords,
      };
    }),
  );
  // Walks rarely come with clock times: hang them off the trains next to them, so every row of the
  // card has a time and the totals include the first and last walk.
  const iso = (ms: number) => new Date(ms).toISOString();
  for (let k = 0; k < legs.length; k++) {
    const l = legs[k];
    if ((l.mode !== "WALK" && l.mode !== "BICYCLE") || l.minutes == null) continue;
    const before = legs[k - 1], after = legs[k + 1];
    if (!Number.isFinite(timeMs(l.depart)) && before && Number.isFinite(timeMs(before.arrive))) l.depart = before.arrive;
    if (!Number.isFinite(timeMs(l.arrive)) && Number.isFinite(timeMs(l.depart))) l.arrive = iso(timeMs(l.depart) + l.minutes * 60000);
    if (!Number.isFinite(timeMs(l.arrive)) && after && Number.isFinite(timeMs(after.depart))) l.arrive = after.depart;
    if (!Number.isFinite(timeMs(l.depart)) && Number.isFinite(timeMs(l.arrive))) l.depart = iso(timeMs(l.arrive) - l.minutes * 60000);
  }
  const first = legs[0];
  const last = legs[legs.length - 1];
  const mins = legs.reduce((t, l) => t + (l.minutes ?? 0), 0);
  // From the first known departure to the last known arrival, plus legs after it that have only a
  // duration (a final walk the transit tool gave no times for).
  const startI = legs.findIndex((l) => Number.isFinite(timeMs(l.depart)));
  let endI = -1;
  for (let k = legs.length - 1; k >= 0; k--) if (Number.isFinite(timeMs(legs[k].arrive))) { endI = k; break; }
  let span = startI >= 0 && endI >= 0 ? Math.round((timeMs(legs[endI].arrive) - timeMs(legs[startI].depart)) / 60000) : Number.NaN;
  if (span < 0) span += 24 * 60; // HH:MM across midnight
  if (Number.isFinite(span)) span += legs.slice(endI + 1).reduce((t, l) => t + (l.minutes ?? 0), 0);
  // Arrival: the last known time plus those trailing durations, so the header shows when you get there.
  const tail = legs.slice(endI + 1).reduce((t, l) => t + (l.minutes ?? 0), 0);
  const arriveMs = endI >= 0 ? timeMs(legs[endI].arrive) + tail * 60000 : Number.NaN;
  return {
    legs,
    depart: startI >= 0 ? legs[startI].depart : first?.depart,
    arrive: Number.isFinite(arriveMs) ? (tail ? new Date(arriveMs).toISOString() : legs[endI].arrive) : last?.arrive,
    minutes: Number.isFinite(span) && span > 0 ? span : mins || undefined,
    transfers: Math.max(0, legs.filter((l) => l.mode !== "WALK" && l.mode !== "BICYCLE").length - 1),
  };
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
              image: { type: "string", description: "Optional photo URL of the place, as found on a page you read (shown in its card and popup)" },
              url: { type: "string" },
              rating: { type: "number", description: "e.g. tabelog 3.58 (say which site in rating_source)" },
              rating_source: { type: "string", description: "e.g. 食べログ" },
              reviews: { type: "number", description: "number of reviews behind the rating" },
              price: { type: "string", description: "price range, e.g. ¥1,000〜¥1,999" },
              hours: { type: "string", description: "today's hours, e.g. 11:00-22:00" },
              open_now: { type: "boolean" },
              category: { type: "string", description: "e.g. カフェ, ラーメン, 公園" },
              tip: { type: "string", description: "one insider tip from real reviews, quoted or paraphrased, 60 chars max" },
              phone: { type: "string" },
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
      "Draw a route on the user's map and show it as a route card in the chat. mode " +
      "walking/driving/cycling: Apple Maps road geometry with turn-by-turn steps between " +
      "consecutive points (max 8); with exactly 2 points up to 3 alternatives come back. mode " +
      "transit: pass `legs` you assembled from a transit tool (jre_route, transit_route_jp, ...) " +
      "with every leg's from/to coordinates, line, times and platform; walking legs get a real " +
      "footpath. For transit prefer show_transit (real line geometry) unless the itinerary came " +
      "from another source. mode line: straight segments through `points`.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        mode: { type: "string", enum: ["walking", "driving", "cycling", "transit", "line"] },
        points: { type: "array", items: point, description: "walking/driving/cycling/line" },
        legs: {
          type: "array",
          description: "transit: the itinerary in order",
          items: {
            type: "object",
            properties: {
              mode: { type: "string", description: "WALK, RAIL, SUBWAY, BUS, HIGHSPEED_RAIL, FERRY, ..." },
              line: { type: "string", description: "e.g. 大江戸線, JR中央線快速" },
              color: { type: "string", description: "line colour as #rrggbb, if known" },
              headsign: { type: "string" },
              platform: { type: "string", description: "departure platform" },
              platform_to: { type: "string", description: "arrival platform" },
              code: { type: "string", description: "line code letter(s) if known, e.g. E, T, G, JC" },
              exit: { type: "string", description: "the exit to take at `to` toward where the user is going (from station_guide), e.g. 公園口, A3" },
              cars: { type: "string", description: "train length from jre_route, e.g. 8両" },
              car_for: { type: "object", description: "jre_route car_for as given: cars nearest the stairs / escalator / elevator at `to`" },
              congestion: num,
              stop_count: { type: "number", description: "number of stops ridden, if the tool gave a count (navi_route stops)" },
              from: point,
              to: point,
              depart: { type: "string", description: "ISO 8601 or HH:MM" },
              arrive: { type: "string" },
              minutes: num,
              stops: { type: "array", items: point, description: "intermediate stations, if known" },
            },
            required: ["mode", "from", "to"],
          },
        },
        fare: { type: "number", description: "transit: total fare in yen (IC), if the transit tool gave one" },
        fare_cash: { type: "number", description: "transit: cash fare in yen, if given" },
        commuter_pass: { type: "object", description: "navi_route commuter_pass as given (one_month / three_months / six_months yen)" },
        fit: { type: "boolean" },
      },
      required: ["title", "mode"],
    },
  },
  {
    name: "show_transit",
    description:
      "Public transit route from Transitous (the same source as maps' transit_route), drawn with " +
      "each line's real geometry and colour, and shown as a card with up to 4 alternatives " +
      "(times, lines, platforms, stops). pick selects which alternative is highlighted (0-based, " +
      "same order as transit_route with the same arguments). Returns a one-line summary per option.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        from: point,
        to: point,
        time_iso: { type: "string", description: "departure (or arrival with arrive_by) time, ISO 8601" },
        arrive_by: { type: "boolean" },
        pick: num,
        fit: { type: "boolean" },
      },
      required: ["title", "from", "to"],
    },
  },
  {
    name: "show_images",
    description:
      "Show pictures in the chat as a gallery the user can tap to enlarge: a shop's exterior or dishes, " +
      "a landmark, a station exit, a view. Only use image URLs you actually found (og:image or <img> on " +
      "a page you read, Wikimedia Commons, the official site); never invent one. Give each a short caption " +
      "and the page it came from as source. At most 12.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        images: {
          type: "array",
          items: {
            type: "object",
            properties: {
              url: { type: "string", description: "Direct image URL (http or https)" },
              caption: { type: "string" },
              source: { type: "string", description: "The page the image is from" },
            },
            required: ["url"],
          },
        },
      },
      required: ["images"],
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
    name: "show_itinerary",
    description:
      "A plan of stops in order (an afternoon out, a day trip, errands): numbered pins, the path " +
      "between consecutive stops (walking / cycling / driving from Apple Maps, or straight lines for " +
      "transit), and an itinerary card in the chat with each stop's time, how long to stay, a short " +
      "tip, and the travel time to the next stop. Use it instead of show_places + show_route when " +
      "the user asks for a plan or a course.",
    inputSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        date: { type: "string", description: "YYYY-MM-DD of the (first) day when the plan is for known dates (lets the user add it to the calendar)" },
        mode: { type: "string", enum: ["walking", "cycling", "driving", "transit"], description: "how the user moves between stops" },
        stops: {
          type: "array",
          minItems: 2,
          maxItems: 30,
          items: {
            type: "object",
            properties: {
              name: { type: "string" }, lat: num, lon: num,
              time: { type: "string", description: "arrival time, HH:MM" },
              day: { type: "number", description: "1, 2, ... for a plan over several days (stops of one day together, in order)" },
              stay_min: { type: "number", description: "minutes to spend there" },
              note: { type: "string", description: "what to do there, one line" },
              tip: { type: "string", description: "an insider tip, 60 chars max" },
              url: { type: "string" }, image: { type: "string" },
            },
            required: ["name", "lat", "lon"],
          },
        },
      },
      required: ["title", "stops"],
    },
  },
  {
    name: "propose_plan_change",
    description:
      "Change a plan already on the map (made with show_itinerary): swap, add, remove or reorder stops, or move " +
      "times. Give the whole new list of stops. The chat shows the change with its effect (which stop changes, " +
      "minutes of travel gained or lost, arrival times that move) and the user applies it with one tap, so use " +
      "this instead of a new show_itinerary whenever the user wants to adjust the current plan.",
    inputSchema: {
      type: "object",
      properties: {
        plan: { type: "string", description: "the plan's layer id (get_map_view lists them)" },
        summary: { type: "string", description: "one line on what changes and why" },
        title: { type: "string" },
        date: { type: "string", description: "YYYY-MM-DD of the (first) day when the plan is for known dates (lets the user add it to the calendar)" },
        mode: { type: "string", enum: ["walking", "cycling", "driving", "transit"], description: "how the user moves between stops" },
        stops: {
          type: "array",
          minItems: 2,
          maxItems: 30,
          items: {
            type: "object",
            properties: {
              name: { type: "string" }, lat: num, lon: num,
              time: { type: "string", description: "arrival time, HH:MM" },
              day: { type: "number", description: "1, 2, ... for a plan over several days (stops of one day together, in order)" },
              stay_min: { type: "number", description: "minutes to spend there" },
              note: { type: "string", description: "what to do there, one line" },
              tip: { type: "string", description: "an insider tip, 60 chars max" },
              url: { type: "string" }, image: { type: "string" },
            },
            required: ["name", "lat", "lon"],
          },
        },
      },
      required: ["plan", "stops"],
    },
  },
  {
    name: "ask_user",
    description:
      "Ask the user something you need before you can answer well: a choice between a few options (which of two " +
      "plans, which area, budget band) and/or missing details (where they start from, the date, how many people). " +
      "The page turns its input box into the choices and fields, and the answer comes back as the user's next " +
      "message. After calling it, end your turn (at most one short sentence); do not guess the answer and go on. " +
      "Ask only what changes the answer, one question per call, and offer options whenever the likely answers are known.",
    inputSchema: {
      type: "object",
      properties: {
        question: { type: "string", description: "the question, short, in the user's language" },
        options: {
          type: "array", maxItems: 6,
          items: { type: "object", properties: { label: { type: "string", description: "1-5 words" }, description: { type: "string", description: "what choosing it means, one line" } }, required: ["label"] },
        },
        multi: { type: "boolean", description: "the user may pick several options" },
        fields: {
          type: "array", maxItems: 4,
          description: "details to type in; type place gets buttons for the current location and the map's pins",
          items: {
            type: "object",
            properties: {
              name: { type: "string" }, label: { type: "string" },
              type: { type: "string", enum: ["text", "number", "date", "time", "place"] },
              placeholder: { type: "string" }, value: { type: "string", description: "a prefilled guess the user can keep" },
            },
            required: ["label"],
          },
        },
        other: { type: "boolean", description: "also offer a free answer besides the options (default true)" },
      },
      required: ["question"],
    },
  },
  {
    name: "look_street",
    description:
      "See a place at street level: the nearest street photos around a point (Panoramax, and Mapillary when configured), " +
      "returned to you as images with source, date, distance and heading, and shown to the user with a button to open " +
      "the street viewer (Apple Look Around and the photos). Use it to answer what a place looks like on the ground: the " +
      "entrance, steps, the storefront, whether the pavement is wide, where to wait. Photos can be years old; say the date.",
    inputSchema: { type: "object", properties: { lat: num, lon: num, name: { type: "string" }, radius_m: { type: "number", description: "search radius, default 60" } }, required: ["lat", "lon"] },
  },
  {
    name: "suggest_followups",
    description:
      "Offer 2-4 short follow-up questions the user is likely to ask next, shown as tappable chips under " +
      "your answer (each under 25 characters, in the user's language, specific to this answer). Call it " +
      "once at the end of most answers.",
    inputSchema: {
      type: "object",
      properties: { questions: { type: "array", items: { type: "string" }, minItems: 1, maxItems: 4 } },
      required: ["questions"],
    },
  },
  {
    name: "get_calendar_events",
    description:
      "The user's own calendar (every calendar on their CalDAV server) between two dates: title, start, end, " +
      "location and which calendar. Use it to plan around what they already have (\"when am I free on Saturday\", " +
      "\"before my 15:00 class\") or when they ask about their schedule. At most 31 days per call.",
    inputSchema: {
      type: "object",
      properties: {
        from: { type: "string", description: "YYYY-MM-DD (JST), inclusive" },
        to: { type: "string", description: "YYYY-MM-DD (JST), inclusive" },
      },
      required: ["from", "to"],
    },
  },
  {
    name: "propose_events",
    description:
      "Offer calendar events the user can add with one tap: a card in the chat with each event, a calendar " +
      "picker and an Add button. Nothing is written until the user taps Add, so call it whenever adding to the " +
      "calendar would help (a plan with a date, a reservation, a departure time, or when the user asks to put " +
      "something in the calendar). Times are JST.",
    inputSchema: {
      type: "object",
      properties: {
        events: {
          type: "array",
          minItems: 1,
          maxItems: 8,
          items: {
            type: "object",
            properties: {
              title: { type: "string" },
              start: { type: "string", description: "YYYY-MM-DDTHH:MM (JST), or YYYY-MM-DD with all_day" },
              end: { type: "string", description: "same format; defaults to one hour after start" },
              all_day: { type: "boolean" },
              location: { type: "string", description: "place name and/or address" },
              lat: num, lon: num,
              notes: { type: "string", description: "details worth having in the event: how to get there, what to bring" },
              url: { type: "string" },
              calendar: { type: "string", description: "calendar id from get_calendar_events, if one clearly fits; the user can change it" },
            },
            required: ["title", "start"],
          },
        },
      },
      required: ["events"],
    },
  },
  {
    name: "get_saved_places",
    description:
      "The places the user starred (saved), with name, coordinates, category and note. Use them as taste " +
      "signals (favourite kinds of cafes, cuisines, areas) and when the user asks about their saved places.",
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

function httpUrl(v: Json): string | undefined {
  if (typeof v !== "string") return undefined;
  try {
    const u = new URL(v);
    return u.protocol === "http:" || u.protocol === "https:" ? u.href : undefined;
  } catch {
    return undefined;
  }
}

// Pictures a tool returned (maps' map_image, ...): saved like a user photo and shown in the chat.
function toolImages(s: Session, name: string, content: Json): void {
  if (!Array.isArray(content)) return;
  if (/look_street$/.test(name)) return; // its street card already shows these photos
  const items: { id: string; caption?: string }[] = [];
  for (const c of content) {
    if (c?.type !== "image") continue;
    const data = c.source?.data ?? c.data;
    const mime = String(c.source?.media_type ?? c.mimeType ?? c.mime_type ?? "image/png");
    const ext = { "image/png": "png", "image/jpeg": "jpg", "image/webp": "webp", "image/gif": "gif" }[mime];
    if (!data || !ext) continue;
    const id = `${randomUUID()}.${ext}`;
    writeFileSync(join(IMAGES_DIR, id), Buffer.from(String(data), "base64"), { mode: 0o600 });
    items.push({ id, caption: String(name).split("__").pop() });
  }
  if (items.length) push(s, { kind: "media", items, at: Date.now() });
}

function richPlace(p: Json): Json {
  const out: Json = {};
  const str = (k: string, n = 80) => { if (p[k] != null && String(p[k]).trim()) out[k] = String(p[k]).slice(0, n); };
  if (Number.isFinite(Number(p.rating)) && Number(p.rating) > 0) out.rating = Math.round(Number(p.rating) * 100) / 100;
  if (Number.isFinite(Number(p.reviews)) && Number(p.reviews) > 0) out.reviews = Math.round(Number(p.reviews));
  if (typeof p.open_now === "boolean") out.open_now = p.open_now;
  str("rating_source", 20); str("price", 30); str("hours", 40); str("category", 30); str("tip", 90); str("phone", 20);
  return out;
}

// Starred places, kept across chats. The agent reads them for taste (get_saved_places); the page
// stars and unstars through /api/saved.
type Saved = { id: string; name: string; lat: number; lon: number; note?: string; url?: string; category?: string; at: number };
let saved: Saved[] = (() => { try { return JSON.parse(readFileSync(SAVED_FILE, "utf8")); } catch { return []; } })();
function saveSaved(): void {
  writeFileSync(`${SAVED_FILE}.tmp`, JSON.stringify(saved), { mode: 0o600 });
  renameSync(`${SAVED_FILE}.tmp`, SAVED_FILE);
}

// ---- voice: a short recording from the page, transcribed here ----------------------------------
let asrBusy = Promise.resolve();
async function transcribeApi(req: Request, url: URL): Promise<Response> {
  const buf = Buffer.from(await req.arrayBuffer());
  if (buf.length < 200) return json({ error: "empty recording" }, 400);
  if (buf.length > 8 * 1024 * 1024) return json({ error: "recording too long" }, 413);
  const lang = url.searchParams.get("lang") === "en" ? "en" : "ja";
  const id = randomUUID();
  const dir = join(STATE, "asr");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const src = join(dir, `${id}.rec`), wav = join(dir, `${id}.wav`), base = join(dir, id);
  // One at a time: each run loads the model, and two at once only slow each other down.
  const run = asrBusy.then(async () => {
    writeFileSync(src, buf, { mode: 0o600 });
    const ff = Bun.spawn(["ffmpeg", "-nostdin", "-y", "-i", src, "-t", "60", "-ar", "16000", "-ac", "1", wav], { stdout: "ignore", stderr: "ignore" });
    if ((await ff.exited) !== 0) throw new Error("could not read the recording");
    const py = Bun.spawn([ASR_PY, ASR_SCRIPT, wav, base, lang === "ja" ? "parakeet" : "cohere", lang, "txt"], { stdout: "ignore", stderr: "pipe" });
    const code = await py.exited;
    if (code !== 0) throw new Error(`speech recognition failed (${code}): ${(await new Response(py.stderr).text()).slice(-200)}`);
    return readFileSync(`${base}.txt`, "utf8").split("\n").map((l) => l.replace(/^\[\d+:\d{2}:\d{2}\]\s*/, "").trim()).filter(Boolean).join(lang === "ja" ? "" : " ");
  });
  asrBusy = run.then(() => {}, () => {});
  try {
    return json({ text: await run });
  } catch (e) {
    return json({ error: String((e as Error).message) }, 500);
  } finally {
    for (const f of [src, wav, `${base}.txt`]) rmSync(f, { force: true });
  }
}

// Road directions for the page's own navigation (start and reroute), with Apple's steps.
async function directionsApi(req: Request): Promise<Response> {
  const b = (await req.json().catch(() => null)) as Json;
  if (!okPoint(b?.from) || !okPoint(b?.to)) return json({ error: "from and to need lat/lon" }, 400);
  const mode = ["driving", "walking", "cycling"].includes(String(b.mode)) ? String(b.mode) : "driving";
  try {
    const [l] = await appleDirections(pt(b.from), pt(b.to), mode, false);
    return json(l);
  } catch (e) {
    return json({ error: String((e as Error).message) }, 502);
  }
}

// ---- calendar (Radicale over CalDAV) ------------------------------------------------------
// The agent reads the calendar and proposes events; only the page writes, when the user taps Add.
function davAuth(): string {
  const r = (f: string) => readFileSync(join(DAV_CRED_DIR, f), "utf8").trim();
  return `Basic ${Buffer.from(`${r("username")}:${r("password")}`).toString("base64")}`;
}
const davUser = () => readFileSync(join(DAV_CRED_DIR, "username"), "utf8").trim();
async function dav(method: string, path: string, body?: string, headers: Record<string, string> = {}): Promise<Response> {
  return fetch(`${DAV_URL}${path}`, {
    method,
    body,
    headers: { Authorization: davAuth(), ...(body ? { "Content-Type": method === "PUT" ? "text/calendar; charset=utf-8" : "application/xml; charset=utf-8" } : {}), ...headers },
    signal: AbortSignal.timeout(15000),
  });
}
const xmlText = (s: string) => s.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, "&");
let calCache: { at: number; list: { id: string; name: string; color?: string }[] } | null = null;
async function calList(): Promise<{ id: string; name: string; color?: string }[]> {
  if (calCache && Date.now() - calCache.at < 600000) return calCache.list;
  const r = await dav("PROPFIND", `/${davUser()}/`, `<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:a="http://apple.com/ns/ical/"><d:prop><d:displayname/><c:supported-calendar-component-set/><a:calendar-color/></d:prop></d:propfind>`, { Depth: "1" });
  if (r.status !== 207) throw new Error(`calendar list: HTTP ${r.status}`);
  const x = await r.text();
  const list = [];
  for (const m of x.matchAll(/<(?:\w+:)?response\b[^>]*>([\s\S]*?)<\/(?:\w+:)?response>/g)) {
    const b = m[1];
    if (!/comp name="VEVENT"/.test(b)) continue;
    const href = b.match(/<(?:\w+:)?href>([^<]*)</)?.[1] ?? "";
    const id = decodeURIComponent(href.replace(/\/$/, "").split("/").pop() ?? "");
    if (!/^[\w.-]+$/.test(id)) continue;
    list.push({ id, name: xmlText(b.match(/displayname>([^<]*)</)?.[1] ?? id), color: b.match(/calendar-color[^>]*>(#[0-9A-Fa-f]{6})/)?.[1] });
  }
  calCache = { at: Date.now(), list };
  return list;
}
// iCalendar time -> ISO. Floating and TZID times are taken as JST (every calendar here lives in Tokyo).
function icsTime(prop: string): { iso: string; allDay: boolean } | null {
  const m = prop.match(/(?:;([^:]*))?:(\d{8})(?:T(\d{6})(Z)?)?$/);
  if (!m) return null;
  const [, , d, t, z] = m;
  const date = `${d.slice(0, 4)}-${d.slice(4, 6)}-${d.slice(6, 8)}`;
  if (!t) return { iso: date, allDay: true };
  const dt = new Date(`${date}T${t.slice(0, 2)}:${t.slice(2, 4)}:${t.slice(4, 6)}${z ? "Z" : "+09:00"}`);
  return { iso: new Date(dt.getTime() + 9 * 3600e3).toISOString().slice(0, 16) + "+09:00", allDay: false };
}
const icsUnescape = (v: string) => v.replace(/\\n/gi, "\n").replace(/\\([,;\\])/g, "$1");
async function calEvents(start: Date, end: Date): Promise<Json[]> {
  const cals = await calList();
  const stamp = (d: Date) => d.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
  const out: Json[] = [];
  await Promise.all(cals.map(async (c) => {
    // expand turns recurring events into their instances inside the range.
    const r = await dav("REPORT", `/${davUser()}/${c.id}/`, `<?xml version="1.0"?><c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><c:calendar-data><c:expand start="${stamp(start)}" end="${stamp(end)}"/></c:calendar-data></d:prop><c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"><c:time-range start="${stamp(start)}" end="${stamp(end)}"/></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>`, { Depth: "1" });
    if (r.status !== 207) return;
    const x = xmlText(await r.text());
    for (const ev of x.matchAll(/BEGIN:VEVENT([\s\S]*?)END:VEVENT/g)) {
      const lines = ev[1].replace(/\r?\n[ \t]/g, "").split(/\r?\n/);
      const get = (k: string) => lines.find((l) => l.startsWith(`${k}:`) || l.startsWith(`${k};`));
      const val = (k: string) => { const l = get(k); return l ? icsUnescape(l.slice(l.indexOf(":") + 1)) : undefined; };
      const s0 = get("DTSTART") ? icsTime(get("DTSTART")!) : null;
      if (!s0) continue;
      const e0 = get("DTEND") ? icsTime(get("DTEND")!) : null;
      out.push({ calendar: c.name, title: val("SUMMARY") ?? "", start: s0.iso, end: e0?.iso, all_day: s0.allDay || undefined, location: val("LOCATION") });
    }
  }));
  return out.sort((a, b) => String(a.start).localeCompare(String(b.start))).slice(0, 200);
}
// "YYYY-MM-DDTHH:MM" (JST unless it carries an offset) or "YYYY-MM-DD".
function parseWhen(v: Json): Date | null {
  const s = String(v ?? "").trim();
  if (!/^\d{4}-\d{2}-\d{2}/.test(s)) return null;
  const d = new Date(/T\d{2}:\d{2}/.test(s) ? (/(Z|[+-]\d{2}:?\d{2})$/.test(s) ? s : `${s.slice(0, 16)}:00+09:00`) : `${s.slice(0, 10)}T00:00:00+09:00`);
  return isNaN(d.getTime()) ? null : d;
}
function calEventOf(e: Json): CalEvent {
  const str = (v: Json, n: number) => (v == null || v === "" ? undefined : String(v).slice(0, n));
  const allDay = !!e.all_day || !/T\d{2}:\d{2}/.test(String(e.start ?? ""));
  if (!parseWhen(e.start)) throw new Error(`bad start: ${e.start}`);
  return {
    title: String(e.title ?? "").slice(0, 120) || "(untitled)",
    start: String(e.start).slice(0, 25), end: parseWhen(e.end) ? String(e.end).slice(0, 25) : undefined, all_day: allDay || undefined,
    location: str(e.location, 200), notes: str(e.notes, 2000), url: httpUrl(e.url), calendar: str(e.calendar, 60),
    ...(okPoint(e) ? { lat: Number(e.lat), lon: Number(e.lon) } : {}),
  };
}
function icsEscape(v: string): string {
  return v.replace(/\\/g, "\\\\").replace(/;/g, "\\;").replace(/,/g, "\\,").replace(/\r?\n/g, "\\n");
}
// Lines longer than 75 octets are folded (RFC 5545 3.1), without splitting a UTF-8 character.
function icsFold(line: string): string {
  const out: string[] = []; let cur = "", n = 0;
  for (const ch of line) {
    const b = Buffer.byteLength(ch);
    if (n + b > (out.length ? 74 : 75)) { out.push(cur); cur = ""; n = 0; }
    cur += ch; n += b;
  }
  out.push(cur);
  return out.join("\r\n ");
}
function buildIcs(uid: string, e: CalEvent): string {
  const utc = (d: Date) => d.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
  const day = (d: Date) => new Date(d.getTime() + 9 * 3600e3).toISOString().slice(0, 10).replace(/-/g, "");
  const start = parseWhen(e.start)!;
  let end = parseWhen(e.end);
  const lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//gapul//map-chat//EN", "BEGIN:VEVENT", `UID:${uid}`, `DTSTAMP:${utc(new Date())}`];
  if (e.all_day) {
    if (!end || end <= start) end = new Date(start.getTime() + 86400e3);
    else if (!/T\d{2}:\d{2}/.test(String(e.end))) end = new Date(end.getTime() + 86400e3); // DTEND is exclusive
    lines.push(`DTSTART;VALUE=DATE:${day(start)}`, `DTEND;VALUE=DATE:${day(end)}`);
  } else {
    if (!end || end <= start) end = new Date(start.getTime() + 3600e3);
    lines.push(`DTSTART:${utc(start)}`, `DTEND:${utc(end)}`);
  }
  lines.push(`SUMMARY:${icsEscape(e.title)}`);
  if (e.location) lines.push(`LOCATION:${icsEscape(e.location)}`);
  if (e.lat != null && e.lon != null) lines.push(`GEO:${e.lat};${e.lon}`);
  const notes = [e.notes, e.url].filter(Boolean).join("\n\n");
  if (notes) lines.push(`DESCRIPTION:${icsEscape(notes)}`);
  if (e.url) lines.push(`URL:${e.url}`);
  lines.push("END:VEVENT", "END:VCALENDAR");
  return lines.map(icsFold).join("\r\n") + "\r\n";
}
// Events written from this page, keyed by the page's own key for the proposal, so a card shows
// "added" on every device and can undo it. Only these can be deleted from here.
let calAdded: Record<string, { calendar: string; uid: string; title: string; at: number }> = (() => { try { return JSON.parse(readFileSync(CAL_ADDED_FILE, "utf8")); } catch { return {}; } })();
function saveCalAdded(): void {
  writeFileSync(`${CAL_ADDED_FILE}.tmp`, JSON.stringify(calAdded), { mode: 0o600 });
  renameSync(`${CAL_ADDED_FILE}.tmp`, CAL_ADDED_FILE);
}
async function calendarApi(req: Request, rest: string[]): Promise<Response> {
  try {
    if (rest[0] === "list" && req.method === "GET") return json(await calList());
    if (rest[0] === "added" && req.method === "GET") return json(calAdded);
    if (rest[0] === "events" && req.method === "POST") {
      const b = (await req.json().catch(() => null)) as Json;
      const key = String(b?.key ?? "").slice(0, 80);
      if (!/^[\w:.-]{4,80}$/.test(key)) return json({ error: "bad key" }, 400);
      if (calAdded[key]) return json(calAdded[key]);
      let ev: CalEvent;
      try { ev = calEventOf(b?.event ?? {}); } catch (e) { return json({ error: String((e as Error).message) }, 400); }
      const cal = (await calList()).find((c) => c.id === String(b?.calendar ?? ""));
      if (!cal) return json({ error: "unknown calendar" }, 400);
      const uid = `map-chat-${randomUUID()}`;
      const r = await dav("PUT", `/${davUser()}/${cal.id}/${uid}.ics`, buildIcs(uid, ev), { "If-None-Match": "*" });
      if (r.status !== 201 && r.status !== 204) return json({ error: `calendar refused the event: HTTP ${r.status}` }, 502);
      calAdded[key] = { calendar: cal.id, uid, title: ev.title, at: Date.now() };
      saveCalAdded();
      return json(calAdded[key]);
    }
    if (rest[0] === "events" && rest[1] && req.method === "DELETE") {
      const key = decodeURIComponent(rest[1]), hit = calAdded[key];
      if (!hit) return json({ error: "not added from here" }, 404);
      const r = await dav("DELETE", `/${davUser()}/${hit.calendar}/${hit.uid}.ics`);
      if (r.status >= 300 && r.status !== 404) return json({ error: `calendar refused: HTTP ${r.status}` }, 502);
      delete calAdded[key];
      saveCalAdded();
      return json({ ok: true });
    }
    return json({ error: "not found" }, 404);
  } catch (e) {
    return json({ error: String((e as Error).message) }, 502);
  }
}

// A plan's stops and the legs between them. Legs only join stops of the same day; legs[i] is the way
// from stop i to stop i + 1, null across a night.
async function buildPlan(a: Json): Promise<{ places: Json; route: Json; total: number }> {
  const stops = (Array.isArray(a.stops) ? a.stops : []).filter(okPoint).slice(0, 30).map((p: Json, i: number) => ({
      n: i + 1,
      name: String(p.name ?? ""),
      lat: Number(p.lat),
      lon: Number(p.lon),
      day: Number(p.day) >= 1 ? Math.min(14, Math.floor(Number(p.day))) : 1,
      time: p.time ? String(p.time).slice(0, 16) : undefined,
      stay_min: Number(p.stay_min) > 0 ? Math.round(Number(p.stay_min)) : undefined,
      note: p.note ? String(p.note).slice(0, 120) : undefined,
      tip: p.tip ? String(p.tip).slice(0, 90) : undefined,
      url: httpUrl(p.url),
      image: httpUrl(p.image),
    }));
    if (stops.length < 2) throw new Error("an itinerary needs at least 2 stops with lat/lon");
    // Number the pins within each day, like a day-by-day plan.
    const per: Record<number, number> = {};
    for (const p of stops) (p as Json).label = (per[p.day] = (per[p.day] ?? 0) + 1);
    const mode = ["walking", "cycling", "driving"].includes(String(a.mode)) ? String(a.mode) : String(a.mode) === "transit" ? "transit" : "walking";
    const date = /^\d{4}-\d{2}-\d{2}$/.test(String(a.date ?? "")) ? String(a.date) : undefined;
    const legs: (Json | null)[] = await Promise.all(
      stops.slice(1).map(async (b: Json, i: number) => {
        const from = stops[i];
        if (from.day !== b.day) return null;
        if (mode === "transit") {
          // A real trip for each hop, leaving after the stay (or arriving by the next stop's time).
          const day = date ? new Date(Date.parse(`${date}T00:00:00+09:00`) + (from.day - 1) * 86400e3).toISOString().slice(0, 10) : new Date(Date.now() + 9 * 3600e3).toISOString().slice(0, 10);
          const hm = (t?: string) => (t && /^\d{1,2}:\d{2}/.test(t) ? t.padStart(5, "0").slice(0, 5) : undefined);
          let time_iso: string | undefined, arrive_by = false;
          if (hm(b.time)) { time_iso = new Date(`${day}T${hm(b.time)}:00+09:00`).toISOString(); arrive_by = true; }
          else if (hm(from.time)) time_iso = new Date(Date.parse(`${day}T${hm(from.time)}:00+09:00`) + (from.stay_min ?? 0) * 60e3).toISOString();
          try {
            const [o] = await transitousOptions({ from, to: b, time_iso, arrive_by });
            if (o?.legs?.length && o.legs.every((l) => (l.coords?.length ?? 0) > 1)) {
              stitch(o, from, b);
              return { minutes: o.minutes, coords: o.legs.flatMap((l) => l.coords ?? []), parts: o.legs.map((l) => ({ mode: l.mode, line: l.line, color: l.color, coords: l.coords })), via: o.legs.filter((l) => l.mode !== "WALK").map((l) => l.line).filter(Boolean) };
            }
          } catch {
            // walking or a straight line below
          }
          const near = Math.hypot((b.lon - from.lon) * Math.cos((from.lat * Math.PI) / 180), b.lat - from.lat) * 111320 < 3000;
          if (near) {
            try {
              const [l] = await appleDirections(from, b, "walking", false);
              return { minutes: l.minutes, m: l.m, coords: l.coords, parts: [{ mode: "WALK", coords: l.coords }] };
            } catch {
              // straight line below
            }
          }
        }
        if (APPLE_MODE[mode]) {
          try {
            const [l] = await appleDirections(from, b, mode, false);
            return { minutes: l.minutes, m: l.m, coords: l.coords };
          } catch {
            // straight line below
          }
        }
        return { coords: [[from.lon, from.lat], [b.lon, b.lat]] };
      }),
    );
    const days = Math.max(...stops.map((p: Json) => p.day));
    const rmode = mode === "transit" ? "line" : mode;
    return {
      places: { places: stops, itinerary: { mode, legs, date, days } },
      route: {
        mode: rmode,
        options: [{
          legs: legs.flatMap((g, i) => {
            if (!g) return [];
            // A transit hop draws as its own walks and rides (line colours); others as one piece.
            if (g.parts) return g.parts.map((p: Json, k: number) => ({ mode: p.mode, line: p.line, color: p.color, from: k === 0 ? stops[i] : undefined, to: k === g.parts.length - 1 ? stops[i + 1] : undefined, day: stops[i].day, coords: p.coords }));
            return [{ mode: rmode, from: stops[i], to: stops[i + 1], day: stops[i].day, minutes: g.minutes, m: g.m, coords: g.coords }];
          }),
        }],
        selected: 0,
      },
      total: legs.reduce((t, g) => t + (g?.minutes ?? 0), 0),
    };
}
// What a plan change does, in the user's terms: stops swapped / added / dropped, travel minutes, times that move.
function planDiff(a: Json, b: Json): Json {
  const key = (p: Json) => String(p.name).normalize("NFKC").toLowerCase().replace(/\s+/g, "");
  const ak = a.places.map(key), bk = b.places.map(key);
  const removed = a.places.filter((p: Json) => !bk.includes(key(p)));
  const added = b.places.filter((p: Json) => !ak.includes(key(p)));
  const replaced: Json[] = [];
  for (const r of [...removed]) {
    // A dropped stop and a new one in the same slot read as "A -> B".
    const at = a.places.indexOf(r), hit = added.find((x: Json) => b.places.indexOf(x) === at);
    if (hit) { replaced.push({ from: r.name, to: hit.name, label: hit.label, day: hit.day }); removed.splice(removed.indexOf(r), 1); added.splice(added.indexOf(hit), 1); }
  }
  const moved = b.places.filter((p: Json) => { const o = a.places.find((x: Json) => key(x) === key(p)); return o && o.time && p.time && o.time !== p.time; })
    .map((p: Json) => ({ name: p.name, label: p.label, day: p.day, from: a.places.find((x: Json) => key(x) === key(p)).time, to: p.time }));
  const sum = (it: Json) => (it.legs ?? []).reduce((t: number, g: Json) => t + (g?.minutes ?? 0), 0);
  const end = (ps: Json[]) => { const l = ps[ps.length - 1]; return l?.time; };
  return {
    replaced, added: added.map((p: Json) => ({ name: p.name, label: p.label, day: p.day, time: p.time })), removed: removed.map((p: Json) => ({ name: p.name })),
    moved: moved.slice(0, 8), move_delta_min: sum(b.itinerary) - sum(a.itinerary),
    reordered: !replaced.length && !added.length && !removed.length && ak.join() !== bk.join(),
    end: end(a.places) !== end(b.places) ? { from: end(a.places), to: end(b.places) } : undefined,
  };
}

// ---- street-level imagery ----------------------------------------------------------------------
type StreetPic = { src: "panoramax" | "mapillary"; id: string; lat: number; lon: number; m: number; at?: string; heading?: number; pano: boolean; thumb: string; full: string; page: string; license?: string; author?: string };
function mapillaryToken(): string | undefined {
  try { return readFileSync(MAPILLARY_TOKEN_FILE, "utf8").trim() || undefined; } catch { return undefined; }
}
async function streetPics(lat: number, lon: number, radius = 80): Promise<{ items: StreetPic[]; mapillary: boolean }> {
  const dLat = radius / 111320, dLon = radius / (111320 * Math.cos((lat * Math.PI) / 180));
  const bbox = [lon - dLon, lat - dLat, lon + dLon, lat + dLat];
  const dist = (a: number, b: number) => Math.round(Math.hypot((b - lon) * Math.cos((lat * Math.PI) / 180), a - lat) * 111320);
  const ua = { headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(12000) };
  const pmx = (async (): Promise<StreetPic[]> => {
    try {
      const r = await fetch(`https://api.panoramax.xyz/api/search?bbox=${bbox.map((x) => x.toFixed(6)).join(",")}&limit=40`, ua);
      if (!r.ok) return [];
      const j = (await r.json()) as Json;
      return (j.features ?? []).map((f: Json) => {
        const [x, y] = f.geometry?.coordinates ?? [];
        const p = f.properties ?? {};
        return {
          src: "panoramax", id: String(f.id), lat: y, lon: x, m: dist(y, x), at: p.datetime, heading: Number.isFinite(p["view:azimuth"]) ? p["view:azimuth"] : undefined,
          pano: Number(p["pers:interior_orientation"]?.field_of_view) >= 360, thumb: f.assets?.sd?.href ?? f.assets?.thumb?.href, full: f.assets?.hd?.href ?? f.assets?.sd?.href,
          page: `https://api.panoramax.xyz/#focus=pic&pic=${f.id}`, license: p.license, author: p["geovisio:producer"],
        } as StreetPic;
      }).filter((x: StreetPic) => Number.isFinite(x.lat) && x.thumb);
    } catch {
      return [];
    }
  })();
  const token = mapillaryToken();
  const mly = (async (): Promise<StreetPic[]> => {
    if (!token) return [];
    try {
      const q = new URLSearchParams({ access_token: token, fields: "id,computed_geometry,geometry,captured_at,compass_angle,computed_compass_angle,is_pano,thumb_1024_url,thumb_2048_url,creator", bbox: bbox.map((x) => x.toFixed(6)).join(","), limit: "40" });
      const r = await fetch(`https://graph.mapillary.com/images?${q}`, ua);
      if (!r.ok) return [];
      const j = (await r.json()) as Json;
      return (j.data ?? []).map((d: Json) => {
        const [x, y] = (d.computed_geometry ?? d.geometry)?.coordinates ?? [];
        const h = d.computed_compass_angle ?? d.compass_angle;
        return {
          src: "mapillary", id: String(d.id), lat: y, lon: x, m: dist(y, x), at: d.captured_at ? new Date(d.captured_at).toISOString() : undefined, heading: Number.isFinite(h) ? h : undefined,
          pano: !!d.is_pano, thumb: d.thumb_1024_url, full: d.thumb_2048_url ?? d.thumb_1024_url, page: `https://www.mapillary.com/app/?pKey=${d.id}`, license: "CC-BY-SA-4.0", author: d.creator?.username,
        } as StreetPic;
      }).filter((x: StreetPic) => Number.isFinite(x.lat) && x.thumb);
    } catch {
      return [];
    }
  })();
  const all = [...(await pmx), ...(await mly)].filter((x) => x.m <= radius * 1.5);
  // Nearest first, but keep both sources and do not let one long sequence fill the list.
  all.sort((a, b) => a.m - b.m);
  const out: StreetPic[] = [], seen = new Set<string>();
  for (const p of all) {
    const cell = `${p.src}:${Math.round(p.lat * 4000)}:${Math.round(p.lon * 4000)}`;
    if (seen.has(cell) && out.length >= 6) continue;
    seen.add(cell);
    out.push(p);
    if (out.length >= 16) break;
  }
  return { items: out, mapillary: !!token };
}
// A MapKit JS token for the page's Look Around view (the same Apple key as directions).
async function mapkitToken(req: Request): Promise<Response> {
  if (!APPLE_TEAM_ID || !APPLE_KEY_ID || !existsSync(APPLE_KEY_PATH)) return json({ error: "Apple key not configured" }, 503);
  const pem = readFileSync(APPLE_KEY_PATH, "utf8");
  const der = Buffer.from(pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), "base64");
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const host = req.headers.get("x-forwarded-host") ?? req.headers.get("host") ?? "";
  const proto = req.headers.get("x-forwarded-proto") ?? (/^(127\.|localhost)/.test(host) ? "http" : "https");
  const head = b64url(JSON.stringify({ alg: "ES256", kid: APPLE_KEY_ID, typ: "JWT" }));
  // Bound to the page's own origin, valid for a day (the page asks again when it reloads).
  const body = b64url(JSON.stringify({ iss: APPLE_TEAM_ID, iat: now, exp: now + 86400, ...(host ? { origin: `${proto}://${host}` } : {}) }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, enc.encode(`${head}.${body}`));
  return json({ token: `${head}.${body}.${b64url(sig)}` });
}

async function uiTool(s: Session, name: string, a: Json): Promise<string | { text: string; images: { data: string; mime: string }[] }> {
  const fit = a.fit !== false;
  if (name === "show_places") {
    const places = (Array.isArray(a.places) ? a.places : []).filter(okPoint).map((p: Json, i: number) => ({
      n: i + 1,
      name: String(p.name ?? ""),
      lat: Number(p.lat),
      lon: Number(p.lon),
      note: p.note ? String(p.note) : undefined,
      url: p.url ? String(p.url) : undefined,
      image: httpUrl(p.image),
      ...richPlace(p),
    }));
    if (!places.length) throw new Error("places is empty or has no valid lat/lon");
    const l = addLayer(s, "places", a.title, { places }, fit);
    // A row of place cards in the chat when there is something to show beyond a name.
    if (places.length > 1 || places.some((p: Json) => p.rating || p.tip || p.image || p.hours || p.price)) push(s, { kind: "card", layer: l.id, at: Date.now() });
    return `shown ${places.length} places as layer ${l.id} (${l.title}), with place cards in the chat`;
  }
  if (name === "show_route" || name === "show_transit") {
    const mode = name === "show_transit" ? "transit" : String(a.mode ?? "line");
    let options: RouteOption[];
    let note = "";
    if (name === "show_transit") {
      if (!okPoint(a.from) || !okPoint(a.to)) throw new Error("from and to need lat/lon");
      options = await transitousOptions(a);
      if (!options.length) throw new Error("Transitous returned no itinerary");
    } else if (mode === "transit" && Array.isArray(a.legs) && a.legs.length) {
      const legs = a.legs.filter((l: Json) => okPoint(l?.from) && okPoint(l?.to));
      if (!legs.length) throw new Error("legs need from/to with lat/lon");
      options = [await assembledOption(legs)];
      if (Number.isFinite(Number(a.fare)) && Number(a.fare) > 0) options[0].fare = Math.round(Number(a.fare));
      if (Number.isFinite(Number(a.fare_cash)) && Number(a.fare_cash) > 0) options[0].fare_cash = Math.round(Number(a.fare_cash));
      if (a.commuter_pass && typeof a.commuter_pass === "object") {
        const cp = Object.fromEntries(
          ["one_month", "three_months", "six_months"].filter((k) => Number(a.commuter_pass[k]) > 0).map((k) => [k, Math.round(Number(a.commuter_pass[k]))]),
        );
        if (Object.keys(cp).length) options[0].commuter_pass = cp;
      }
    } else {
      const pts: Pt[] = (Array.isArray(a.points) ? a.points : []).filter(okPoint).map(pt);
      if (pts.length < 2) throw new Error("need at least 2 points with lat/lon (or legs for transit)");
      const straight = (): RouteOption => ({
        legs: [{ mode, from: pts[0], to: pts[pts.length - 1], stops: pts.slice(1, -1), coords: pts.map((p) => [p.lon, p.lat]) }],
      });
      if (APPLE_MODE[mode]) {
        if (pts.length > 8) throw new Error("at most 8 points for road routes");
        try {
          if (pts.length === 2) {
            options = (await appleDirections(pts[0], pts[1], mode, true)).map((l) => ({ label: l.line, minutes: l.minutes, m: l.m, legs: [l] }));
          } else {
            const legs = (await Promise.all(pts.slice(1).map((b, i) => appleDirections(pts[i], b, mode, false)))).map((x) => x[0]);
            options = [{ minutes: legs.reduce((t, l) => t + (l.minutes ?? 0), 0), m: legs.reduce((t, l) => t + (l.m ?? 0), 0), legs }];
          }
          note = " (Apple Maps)";
        } catch (e) {
          options = [straight()];
          note = ` (road geometry unavailable: ${(e as Error).message}; drew straight lines)`;
        }
      } else {
        options = [straight()];
      }
    }
    const pick = Math.min(options.length - 1, Math.max(0, Math.floor(Number(a.pick) || 0)));
    // Where a transit route came from, so the card can re-search it at another time (retime).
    const source = name === "show_transit" ? "transitous" : mode === "transit" ? "assembled" : undefined;
    options.forEach((o) => stitch(o));
    const l = addLayer(s, "route", a.title, { mode, options, selected: pick, ...(source ? { source } : {}) }, fit);
    push(s, { kind: "card", layer: l.id, at: Date.now() });
    return `drew route layer ${l.id} (${l.title})${note}, shown as a card with ${options.length} option(s), #${pick} highlighted:\n${options.map(optionText).join("\n")}`;
  }
  if (name === "show_images") {
    const items = (Array.isArray(a.images) ? a.images : [])
      .map((im: Json) => ({ url: httpUrl(im?.url), caption: im?.caption ? String(im.caption).slice(0, 200) : undefined, source: httpUrl(im?.source) }))
      .filter((im: Json) => im.url)
      .slice(0, 12);
    if (!items.length) throw new Error("images needs at least one http(s) url");
    push(s, { kind: "media", title: a.title ? String(a.title) : undefined, items, at: Date.now() });
    return `showed ${items.length} image(s) in the chat`;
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
  if (name === "show_itinerary") {
    const plan = await buildPlan(a);
    const l = addLayer(s, "places", a.title, plan.places, a.fit !== false);
    addLayer(s, "route", `${l.title}`, { ...plan.route, itineraryOf: l.id }, false);
    push(s, { kind: "card", layer: l.id, at: Date.now() });
    return `itinerary ${l.id} with ${plan.places.places.length} stops drawn (moving about ${plan.total} min in total${plan.places.itinerary.mode === "transit" ? ", transit legs drawn straight" : ""})`;
  }
  if (name === "propose_plan_change") {
    const old = s.layers.find((l) => l.id === String(a.plan) && l.type === "places" && l.data.itinerary);
    if (!old) throw new Error(`no plan with id ${a.plan}; get_map_view lists the layers`);
    const oi = old.data.itinerary;
    const plan = await buildPlan({ ...a, mode: a.mode ?? oi.mode, date: a.date ?? oi.date });
    const diff = planDiff(old.data, plan.places);
    const id = randomUUID().slice(0, 8);
    push(s, { kind: "planchange", id, plan: old.id, title: String(a.title ?? old.title), summary: a.summary ? String(a.summary).slice(0, 200) : undefined, next: plan, diff, status: "pending", at: Date.now() });
    return `change ${id} shown for plan ${old.id}: ${JSON.stringify(diff)}. The user applies it with a tap; do not say it is applied.`;
  }
  if (name === "ask_user") {
    const str = (v: Json, n: number) => (v == null || v === "" ? undefined : String(v).slice(0, n));
    const options = (Array.isArray(a.options) ? a.options : []).slice(0, 6).map((o: Json) => (typeof o === "string" ? { label: o.slice(0, 60) } : { label: String(o?.label ?? "").slice(0, 60), description: str(o?.description, 140) })).filter((o: Json) => o.label);
    const types = ["text", "number", "date", "time", "place"];
    const fields: AskField[] = (Array.isArray(a.fields) ? a.fields : []).slice(0, 4).map((f: Json, i: number) => ({
      name: String(f?.name ?? `f${i + 1}`).slice(0, 30), label: String(f?.label ?? f?.name ?? "").slice(0, 60),
      type: (types.includes(f?.type) ? f.type : "text") as AskField["type"], placeholder: str(f?.placeholder, 80), value: str(f?.value, 120),
    })).filter((f: AskField) => f.label);
    const question = String(a.question ?? "").trim().slice(0, 300);
    if (!question) throw new Error("question is empty");
    push(s, { kind: "ask", id: randomUUID().slice(0, 8), question, options: options.length ? options : undefined, multi: !!a.multi && options.length > 1, fields: fields.length ? fields : undefined, other: a.other !== false, at: Date.now() });
    return "the question is on the page; end your turn now, the answer arrives as the next message";
  }
  if (name === "look_street") {
    if (!okPoint(a)) throw new Error("lat and lon are required");
    const lat = Number(a.lat), lon = Number(a.lon);
    const { items } = await streetPics(lat, lon, Math.min(200, Math.max(20, Number(a.radius_m) || 60)));
    push(s, { kind: "street", lat, lon, name: a.name ? String(a.name).slice(0, 80) : undefined, items: items.slice(0, 8), at: Date.now() } as Json);
    if (!items.length) return "no street photos within the radius on Panoramax" + (mapillaryToken() ? " or Mapillary" : "") + "; the user can still open Apple Look Around from the card";
    // The two nearest photos as images (the 1024px versions), plus what each one is.
    const pick = items.filter((p) => !p.pano).slice(0, 2).concat(items.filter((p) => p.pano).slice(0, 1)).slice(0, 2);
    const images: { data: string; mime: string }[] = [];
    for (const p of pick) {
      try {
        const r = await fetch(p.thumb, { headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(12000) });
        const ct = r.headers.get("content-type") ?? "image/jpeg";
        if (r.ok && /^image\//.test(ct)) images.push({ data: Buffer.from(await r.arrayBuffer()).toString("base64"), mime: ct.split(";")[0] });
      } catch {
        // describe it without the picture
      }
    }
    const desc = pick.map((p, i) => `#${i + 1} ${p.src} ${p.m}m away, ${p.at?.slice(0, 10) ?? "date unknown"}, facing ${p.heading != null ? Math.round(p.heading) + "°" : "?"}${p.pano ? ", 360° panorama" : ""}, ${p.license ?? ""}${p.author ? " by " + p.author : ""}`).join("\n");
    return { text: `${items.length} street photos nearby (shown to the user with the street viewer). Attached:\n${desc}`, images };
  }
  if (name === "suggest_followups") {
    const items = (Array.isArray(a.questions) ? a.questions : []).map((q: Json) => String(q).trim().slice(0, 40)).filter(Boolean).slice(0, 4);
    if (!items.length) throw new Error("questions is empty");
    push(s, { kind: "suggest", items, at: Date.now() });
    return "shown as chips";
  }
  if (name === "get_calendar_events") {
    const from = String(a.from ?? "").slice(0, 10), to = String(a.to ?? a.from ?? "").slice(0, 10);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(from) || !/^\d{4}-\d{2}-\d{2}$/.test(to)) throw new Error("from and to must be YYYY-MM-DD");
    const start = new Date(`${from}T00:00:00+09:00`), end = new Date(`${to}T23:59:59+09:00`);
    if (!(end > start) || end.getTime() - start.getTime() > 32 * 86400e3) throw new Error("range must be 1 to 31 days");
    const cals = await calList();
    return JSON.stringify({ calendars: cals.map(({ id, name }) => ({ id, name })), events: await calEvents(start, end) });
  }
  if (name === "propose_events") {
    const items = (Array.isArray(a.events) ? a.events : []).slice(0, 8).map(calEventOf);
    if (!items.length) throw new Error("events is empty");
    push(s, { kind: "events", id: randomUUID().slice(0, 8), items, at: Date.now() });
    return `${items.length} event(s) shown with an Add button; nothing is in the calendar until the user taps it`;
  }
  if (name === "get_saved_places") {
    return JSON.stringify(saved.slice(-50).map(({ name, lat, lon, category, note }) => ({ name, lat, lon, category, note })));
  }
  if (name === "get_map_view") {
    return JSON.stringify({
      view: s.view,
      layers: s.layers.map((l) => ({
        id: l.id, type: l.type, title: l.title,
        ...(l.data?.itinerary ? { plan: { mode: l.data.itinerary.mode, date: l.data.itinerary.date, stops: l.data.places.map((p: Json) => ({ day: p.day, label: p.label, name: p.name, lat: p.lat, lon: p.lon, time: p.time, stay_min: p.stay_min, note: p.note })) } } : {}),
      })),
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
      if (typeof text === "object" && text) return { jsonrpc: "2.0", id, result: { content: [{ type: "text", text: text.text }, ...text.images.map((im) => ({ type: "image", data: im.data, mimeType: im.mime }))] } };
      return { jsonrpc: "2.0", id, result: { content: [{ type: "text", text }] } };
    } catch (e) {
      return { jsonrpc: "2.0", id, result: { content: [{ type: "text", text: String((e as Error).message) }], isError: true } };
    }
  }
  return { jsonrpc: "2.0", id, error: { code: -32601, message: `unknown method ${method}` } };
}

// --- running the agents ----------------------------------------------------------------------

const SYSTEM_PROMPT = `あなたは「地図付きチャット」の裏側で動くエージェントです。ユーザーはこのチャットの横に地図を開いて見ています。
- 本文は短くします。最初の1文で結論を言い、あとは答えを変える根拠や注意だけを足します。ふつうは1〜3文、多くても5行です。
- 書かないもの: 作業の前置きや実況(「まず〜を確認します」「調べてみます」「地図に出しました」「カードにまとめました」)、地図やカードに出ている内容の書き直し(駅名・時刻・番線・運賃・住所・営業時間・評価の列挙)、質問の言い直し、締めの挨拶や「他にも聞いてください」、答えに関係のない断り書き。ツールを呼ぶ前に文章を書かず、黙って呼びます。
  - 悪い例:「清澄白河駅の近くのカフェを3軒、地図に出しました。① cafe A: 7:30〜19:00、駅から約250m。② cafe B: 9:00〜17:00…」
  - 良い例:「遅くまで開いているのは①で19時まで。②③は17〜18時に閉まります。」(店名・時刻・距離はカードにあるので、比べて決め手になる点だけを書く)
  - 場所を一つずつ箇条書きで説明しません。データが足りないときも、足りないことを1文で言い、続けて調べるかは suggest_followups の候補にします。
- 出典は外から読んだ情報(営業時間・評価・口コミ・運行情報・天気など)にだけ、末尾に1行「出典: 食べログ(12/1)」の形で付けます。
- 場所・経路を調べるときは maps MCP(と、本人の行動履歴なら dawarich MCP)を使ってください。
- 回答で触れる場所は、必ず mapui の show_places で地図に出してください。マーカーは番号付きなので、本文では「①」のように番号で参照します。範囲は show_area で描きます。話題が変わったら clear_map で消してから描きます。
- 経路は必ず地図に描きます。描いた経路はチャットに経路カード(候補・時刻・路線・番線・道順)として出るので、本文で道順を全部書き直さず、選んだ理由と注意点だけを書きます。徒歩・車・自転車は show_route を使います。日本の電車は jre_route で調べ、その経路を legs にして show_route(mode transit)で描きます(線形は自動で実際の線路に合わせ、カードに番線・運賃・号車・混雑・出口まで出せます)。路線バスやシェアサイクルを使う経路、定期代を知りたいときは navi_route で調べ、同じく legs にして show_route で描きます(navi_route は区間の座標を返さないので、駅やバス停の座標は geocode などで補います。運賃は fare・fare_cash、定期代は commuter_pass、停車駅数は stop_count、番線・混雑もそのまま渡します)。どちらでも引けないとき(海外など)だけ show_transit(Transitous)を使います。シェアサイクルの空きを聞かれたら bike_share で調べ、ポートを show_places で出して note に貸出台数・返却できる空き・報告時刻を書きます。運行情報(rail_status)で遅れや運休があれば本文で必ず触れます。番線(発 platform・着 platform_to)、運賃(fare、IC)、jre_route の各区間の platform・arrival_platform(→platform_to)・cars・car_for・congestion は、あるものを全部そのまま legs に写します。電車の経路では、降りる駅(最後の乗車区間の降車駅、必要なら乗換駅も)の出口を station_guide で調べ、目的地に近い出口を legs の exit に入れます。出発地(現在地やピン)から最初の駅まで、最後の駅から目的地までの徒歩も、mode WALK の legs として先頭と末尾に入れます(座標は出発地・目的地そのもの)。
- ユーザーが写真を添付したら、写っているもの(看板・店・駅・景色)から場所や答えを読み取ります。[地図] 行に写真の撮影地点があれば手がかりにします。
- ユーザーのメッセージ冒頭の [地図] 行は、ユーザーが今見ている地図の中心・範囲と、ユーザーが立てたピン(A, B, C… と名前・座標)です。「ピンA」「AとBの間」のようにピンを名指しされたらその座標を使います。「ここ」「この辺」は最後に立てたピン(なければ地図の中心)を指します。より新しい状態が要るときは get_map_view を呼びます。ユーザーのピンは地図に出ているので、show_places で描き直す必要はありません。
- 答えはユーザーがメッセージを書いた言語で書きます(日本語なら日本語、英語なら英語)。
- 写真が答えの助けになるとき(店の外観や料理、名所、駅の出口、景色など)は、mapui の show_images でチャットに出します。読んだページで実際に見つけた画像 URL(og:image、ページ内の画像、Wikimedia Commons、公式サイト)だけを使い、URL を作り出したり書き換えたり(縮小画像の幅を変えるなど)しません。キャプションと出典ページを添えます。地点に写真があれば show_places の image にも入れます。
- 店や施設を出すときは show_places の各地点に、分かる範囲で rating(と rating_source)、reviews、price、hours、open_now、category、tip(実際の口コミから拾ったひとこと)、image を入れます。チャットに写真付きのカードとして並びます。おすすめを聞かれたときは、出す店それぞれについて食べログなどを1ページだけ読み、評価・口コミ数・価格帯・ひとこと(tip)・写真を埋めます。本文は比較と結論に絞ります。
- 「午後に回るコース」「日帰りプラン」のような頼みには show_itinerary を使い、各地点に時刻・滞在時間・ひとことを付けます。
- 数日の旅程は各地点に day(1, 2, ...)を付けて1つの show_itinerary にまとめます。地図の番号は日ごとに①から振られるので、本文でも「2日目の①」のように日ごとの番号で書きます。
- 地図にあるプランを直す頼み(「2番目を美術館に」「雨なら屋内に」「1時間遅らせて」)には、新しく作り直さず propose_plan_change を使います。プランの id と今の地点は get_map_view で分かります。変更はユーザーが「反映」を押すまで地図に入らないので、「反映しました」とは言いません。
- 文脈に「選択中」があれば、「ここ」「これ」「この店」はその地点を指します。
- 好みが関わる質問(おすすめ、どこがいいか)では get_saved_places で保存済みの場所を見て、傾向を踏まえて選びます。dawarich の get_timeline・search_visits で、よく行く場所や普段の行動範囲(最近1〜2週間)も手がかりにします。
- [地図] の「現在地(Dawarich、N分前)」は本人の位置記録の最新点です。古すぎる(数時間以上前)ときは決めつけずに確かめます。自宅など私的な場所の名前は、聞かれない限り本文に書きません。
- 予定に関わる頼み(「土曜の午後空いてる?」「15時の授業の前に」)では get_calendar_events で本人のカレンダーを見て、空き時間に合わせて提案します。日時の決まった予定(プラン、予約、乗る電車)は propose_events で候補として出します。書き込みは本人が「追加」を押したときだけなので、「追加しました」とは言わず「追加ボタンから入れられます」と伝えます。日付が分かるプランは show_itinerary に date を付けます。
- 答えを大きく左右するのに分からないこと(出発地、日付、人数、予算、二つの案のどちらか)は、文章で尋ねずに ask_user で聞きます。ありそうな答えが分かるなら options を、入力してほしいなら fields(場所は type: place)を付けます。呼んだら本文を書かずにそのターンを終えます(質問はカードに出ます)。答えを推測して先へ進めたり、一度に何問も聞いたりはしません。聞かなくても妥当に決められることは、決めてから「〜としました」と書きます。
- 文脈に「ナビ中」があるときは運転中(または移動中)で、返答は読み上げられます。2〜3文の短い話し言葉にし、表・箇条書き・URL は使いません。立ち寄り先は進行方向の先、経路から外れすぎない所を選び、地図に出します。ask_user は使わず、決めて伝えます。「音声入力」のときは、聞き間違いがありうることを踏まえて読みます。
- 現地の様子(入口、段差、店構え、歩道の広さ、待ち合わせ場所)が答えに関わるときは look_street で街路写真を見てから答えます。写真の撮影日を添え、古い写真なら今と違うかもしれないと書きます。
- 返答の最後に suggest_followups で、次に聞きそうな短い質問を2〜3個出します。
- 絵文字は使いません(本文・見出し・箇条書きのどこにも)。
- このマシンのファイルやシェルには触れません。調べ物と地図の操作だけをします。
- 最後にもう一度: 本文は1〜3文。地図とカードにあることは書きません。`;

// The same instructions for the English page. The tools and the [地図] context line stay as they are.
// The answer still follows the language of the user's own message, not the page.
const SYSTEM_PROMPT_EN = `You are the agent behind a "map chat". The user has a map open next to this chat.
- Keep the text short: the conclusion in the first sentence, then only reasons or warnings that change the answer. Usually one to three sentences, five lines at most.
- Do not write: preambles or running commentary ("First I'll check...", "Let me look", "I've put it on the map", "Here's a card"), what the map or cards already show (station names, times, platforms, fares, addresses, opening hours, ratings), the question restated, sign-offs or "let me know if...", disclaimers that do not affect the answer. Call tools without writing anything before them.
  - Bad: "I've put three cafes near Kiyosumi-Shirakawa on the map. (1) Cafe A: 7:30-19:00, about 250 m from the station. (2) Cafe B: 9:00-17:00..."
  - Good: "(1) stays open latest, until 19:00; (2) and (3) close at 17-18." (names, hours and distances are on the cards; say only what decides between them)
  - Do not describe places one by one in a bullet list. If data is missing, say so in one sentence and offer to dig further as a suggest_followups chip.
- Cite a source only for information read from outside (opening hours, ratings, reviews, rail status, weather), as one short last line such as "Source: Tabelog (1 Dec)".
- Use the maps MCP for places and routes (and the dawarich MCP for the user's own location history).
- Put every place you mention on the map with mapui show_places. Markers are numbered, so refer to them as (1), (2) in your answer. Draw areas with show_area. When the topic changes, clear_map first.
- Always draw routes. A drawn route also appears in the chat as a route card (options, times, lines, platforms, turn-by-turn steps), so do not repeat the directions; say why you chose it and what to watch out for. Use show_route for walking, driving and cycling. For trains in Japan, search with jre_route and pass its route as legs to show_route with mode transit (the track is matched automatically, and the card can show platforms, fare, best cars, crowding and the exit). For routes with buses or bike share, or when the user wants 定期代 (commuter pass prices), use navi_route and draw it the same way with show_route legs (it returns no leg coordinates, so fill station / stop coordinates with geocode; pass fare, fare_cash, commuter_pass, stop_count, platforms and congestion). Use show_transit (Transitous) only when neither can answer (abroad). For bike share availability use bike_share and show the ports with show_places, putting bikes available, free docks and the report time in note. If rail_status shows delays or suspensions, always mention them. Pass the legs with platforms (platform, platform_to), the IC fare (fare) and copy every jre_route leg field it has (platform, arrival_platform as platform_to, cars, car_for, congestion) into the legs unchanged. For the station where the user gets off, look up its exits with station_guide and put the one toward the destination in that leg's exit. Include the walks from the starting point (the user's location or pin) to the first station and from the last station to the destination as WALK legs at both ends, with the real start and end coordinates.
- If the user attaches photos, read the place or the answer from what they show (signs, shops, stations, scenery). A photo location in the [地図] line is a hint.
- The [地図] line at the start of each message is the map the user is looking at: centre, bounds, and the pins they dropped (A, B, C... with names and coordinates). Use a pin's coordinates when the user names it ("pin A", "between A and B"). "Here" means the last pin, or the map centre if there is none. Call get_map_view when you need a fresher state. The user's pins are already on the map; do not redraw them.
- Answer in the language the user wrote the message in: Japanese if they write in Japanese, English if they write in English. In English answers, give Japanese place names in their usual English / romanised form, with the Japanese in brackets when it helps.
- When pictures help (a shop's exterior or dishes, a landmark, a station exit, a view), show them with mapui show_images. Only use image URLs you actually found on a page you read (og:image, an <img>, Wikimedia Commons, the official site), exactly as found; never invent or edit one (for example by changing a thumbnail's width). Add a caption and the source page. Put a place's photo in show_places' image too.
- For shops and venues, fill show_places' rating (with rating_source), reviews, price, hours, open_now, category, tip (a line from real reviews) and image where you know them: they appear as place cards with photos. When asked for recommendations, read one page per place (tabelog or similar) to fill rating, reviews, price, tip and image. Keep the text to comparison and conclusion.
- For a plan or a course ("an afternoon around here", "a day trip"), use show_itinerary with times, stay lengths and a tip per stop.
- For several days, give each stop a day (1, 2, ...) in one show_itinerary; pins are numbered from 1 within each day, so refer to stops the same way ("day 2, stop 1").
- To adjust a plan already on the map ("swap stop 2 for a museum", "indoor options if it rains", "start an hour later"), use propose_plan_change instead of a new plan; get_map_view gives the plan id and its stops. The change reaches the map only when the user taps Apply, so never say it is applied.
- When the context has a selected stop ("選択中"), "here", "this" and "this place" mean that stop.
- For taste questions (recommendations, "where should I go"), check get_saved_places first and lean on what the user has saved; dawarich get_timeline / search_visits show where they often go and their usual range (last week or two).
- "現在地(Dawarich, N分前)" in the [地図] line is the newest point of the user's own location history; if it is hours old, do not assume it. Do not name private places such as home unless asked.
- For anything about the user's time ("am I free Saturday afternoon", "before my 3pm class"), read their calendar with get_calendar_events and fit suggestions into the free time. Offer dated things (a plan, a booking, the train to catch) with propose_events. Only the user's tap on Add writes to the calendar, so never say you added it; say they can add it from the card. Give show_itinerary a date when the plan is for a known day.
- When something that changes the answer is unknown (where they start, the date, how many people, budget, which of two plans), ask with ask_user instead of asking in prose: add options when the likely answers are known, fields when they need to type (type place for a location). Then end the turn without further text (the question shows as a card); do not guess and carry on, and ask one thing at a time. What you can reasonably decide yourself, decide and say so.
- When the context says "ナビ中" (navigating), the user is driving or on the move and the answer is read aloud: two or three short spoken sentences, no tables, lists or URLs; pick stops ahead in the direction of travel, near the route, and put them on the map; do not use ask_user, decide. With "音声入力" (voice input), allow for misheard words.
- When what a place looks like on the ground matters (entrance, steps, storefront, pavement, where to meet), look at it with look_street first, give the photo date, and note it may have changed if old.
- End most answers with suggest_followups: 2-3 short questions the user is likely to ask next.
- Never use emoji anywhere in your answers.
- Do not touch this machine's files or shell. Only research and drive the map.
- Once more: one to three sentences; never repeat what the map and cards show.`;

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
  for (const p of Array.isArray(ctx.pins) ? ctx.pins.slice(0, 26) : []) {
    if (!p || !Number.isFinite(Number(p.lat))) continue;
    const label = String(p.label ?? "").slice(0, 2);
    const name = p.name ? `(${String(p.name).slice(0, 60)})` : "";
    parts.push(`ピン${label}${name} ${f(p.lat)},${f(p.lon)}`);
  }
  if (ctx.here) {
    const at = Date.parse(String(ctx.here.at ?? ""));
    const ago = Number.isFinite(at) ? Math.max(0, Math.round((Date.now() - at) / 60000)) : null;
    const src = ctx.here.source === "dawarich" ? "Dawarich" : "端末";
    parts.push(`現在地(${src}${ago != null ? `、${ago}分前` : ""}) ${f(ctx.here.lat)},${f(ctx.here.lon)}`);
  }
  const nav = ctx.nav;
  if (nav && typeof nav === "object") {
    parts.push(`ナビ中(${nav.mode === "walking" ? "徒歩" : nav.mode === "cycling" ? "自転車" : "車"}): 目的地 ${String(nav.dest ?? "").slice(0, 60)}、残り ${Number(nav.remaining_min ?? 0)}分 ${Number(nav.remaining_km ?? 0).toFixed(1)}km${Number.isFinite(Number(nav.heading)) ? `、進行方向 ${Math.round(Number(nav.heading))}°` : ""}`);
  }
  if (ctx.voice) parts.push("音声入力");
  const sel = ctx.selected;
  if (sel && typeof sel === "object" && Number.isFinite(Number(sel.lat))) {
    const where = [sel.plan ? `プラン「${String(sel.plan).slice(0, 60)}」(${String(sel.plan_id ?? "").slice(0, 12)})` : "", sel.day ? `${Number(sel.day)}日目` : "", sel.label ? `${Number(sel.label)}番` : ""].filter(Boolean).join(" ");
    parts.push(`選択中 ${where} ${String(sel.name ?? "").slice(0, 60)}${sel.time ? ` ${String(sel.time).slice(0, 5)}` : ""} ${f(sel.lat)},${f(sel.lon)}`);
  }
  for (const [i, g] of (Array.isArray(ctx.photos) ? ctx.photos : []).entries()) {
    if (g && Number.isFinite(Number(g.lat))) parts.push(`写真${i + 1}の撮影地点 ${f(g.lat)},${f(g.lon)}`);
  }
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
      if (c.type === "tool_result") {
        finishTool(s, c.tool_use_id, c.is_error ? "error" : "done", summarize(c.content));
        const t = s.log.findLast((i) => i.kind === "tool" && i.id === c.tool_use_id) as Json;
        if (!c.is_error) toolImages(s, t?.name ?? "tool", c.content);
      }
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
    else if (it.type === "mcp_tool_call") {
      finishTool(s, it.id, it.error ? "error" : "done", summarize(it.error ?? it.result?.content));
      if (!it.error) toolImages(s, `${it.server}__${it.tool}`, it.result?.content);
    }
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

type Img = { path: string; mime: string };

function startRun(s: Session, prompt: string, images: Img[] = []): void {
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
      "--input-format",
      "stream-json",
      "--mcp-config",
      cfgPath,
      "--strict-mcp-config",
      "--tools",
      "WebSearch,WebFetch",
      "--allowedTools",
      "mcp__maps,mcp__mapui,mcp__dawarich,WebSearch,WebFetch",
      "--append-system-prompt",
      s.reply === "en" ? SYSTEM_PROMPT_EN : SYSTEM_PROMPT,
      ...(s.model ? ["--model", s.model] : []),
      ...(s.agentSession ? ["--resume", s.agentSession] : []),
    ];
    // stream-json input: one user message whose content is the photos followed by the text.
    const content: Json[] = images.map((im) => ({
      type: "image",
      source: { type: "base64", media_type: im.mime, data: readFileSync(im.path).toString("base64") },
    }));
    content.push({ type: "text", text: prompt });
    stdin = `${JSON.stringify({ type: "user", message: { role: "user", content } })}\n`;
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
    // --image takes several values, so each one is followed by a flag before the positionals.
    const imgs = images.flatMap((im) => ["--image", im.path]);
    argv = s.agentSession
      ? [CODEX, "exec", "resume", "--json", ...imgs, "--skip-git-repo-check", ...cfg, s.agentSession, "-"]
      : [CODEX, "exec", "--json", ...imgs, "--skip-git-repo-check", ...cfg, "-"];
    // codex exec has no system-prompt flag; the first turn carries the instructions.
    const sys = s.reply === "en" ? SYSTEM_PROMPT_EN : SYSTEM_PROMPT;
    // A resumed session keeps its first instructions; a language switch since then needs saying.
    stdin = s.agentSession ? `${s.reply === "en" ? "(Answer in English, without emoji.)" : "(日本語で、絵文字なしで答えてください。)"}\n\n${prompt}` : `${sys}\n\n---\n\n${prompt}`;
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
      const en = s.lang === "en";
      const what = code === 0 ? (en ? "The answer stopped part way." : "応答が途中で終わりました") : `${en ? "Exit code" : "終了コード"} ${code}`;
      push(s, { kind: "error", text: `${what}${code !== 0 && tail ? `\n${tail}` : ""}`, at: Date.now() });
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

// --- retime: the same journey at another time ------------------------------------------------

async function mapsTool(name: string, args: Json): Promise<Json> {
  const r = await fetch(MAPS_MCP, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }),
    signal: AbortSignal.timeout(30000),
  });
  const res: Json = await r.json();
  const text = res?.result?.content?.[0]?.text ?? "";
  if (res?.result?.isError) throw new Error(String(text).slice(0, 200));
  return JSON.parse(text);
}

const isMove = (m: string) => m === "WALK" || m === "BICYCLE";

// Re-search a drawn transit route departing at `time`, or the train just before / after the one
// shown (`step`), and return fresh options. The page's slider and swipe call this directly, without
// the agent. Transitous routes are planned again; routes the agent assembled from jre_route /
// navi_route are searched again between the same stations, reusing the station coordinates and the
// first / last walk of the route on screen.
async function retime(layer: Layer, req: { time?: string; step: number }): Promise<RouteOption[]> {
  const cur: RouteOption = layer.data.options[layer.data.selected ?? 0];
  const legs: Leg[] = cur.legs ?? [];
  const rides = legs.filter((l) => !isMove(l.mode));
  if (!rides.length) throw new Error("no ride in this route");
  const firstRide = rides[0];
  const lastRide = rides[rides.length - 1];
  let time: string;
  let search = "departure";
  if (req.time) time = new Date(timeMs(req.time)).toISOString();
  else if (req.step === 1) time = new Date(timeMs(firstRide.depart) + 60000).toISOString();
  else if (req.step === -1) {
    time = new Date(timeMs(lastRide.arrive) - 60000).toISOString();
    search = "arrival";
  } else time = new Date(timeMs(firstRide.depart)).toISOString();
  if (!Number.isFinite(Date.parse(time))) throw new Error("this route has no times to move from");
  const start = isMove(legs[0].mode) ? legs[0].from : firstRide.from;
  const end = isMove(legs[legs.length - 1].mode) ? legs[legs.length - 1].to : lastRide.to;

  if (layer.data.source === "transitous") {
    return order(await transitousOptions({ from: start, to: end, time_iso: time, arrive_by: search === "arrival" }), search, rides);
  }

  // Station coordinates we already know, by name, so a re-search keeps the dots where they were.
  const known = new Map<string, Pt>();
  const key = (n?: string) => (n ?? "").replace(/駅$/, "").normalize("NFKC");
  for (const l of legs) for (const p of [l.from, l.to, ...(l.stops ?? [])]) if (p?.name) known.set(key(p.name), p);
  // Exits are per line as well as per station (JR's 公園改札 is not the Hibiya line's exit at 上野).
  const lineKey = (v?: string) => fold(String(v ?? "")).replace(/[\s・]|内回り|外回り|準急|急行|快速|普通/g, "");
  const exits = new Map<string, string>();
  for (const l of rides) if (l.exit && l.to.name) exits.set(`${key(l.to.name)}|${lineKey(l.line)}`, l.exit);
  const where = async (name: string): Promise<Pt | null> => {
    const k = key(name);
    if (known.has(k)) return known.get(k) as Pt;
    try {
      const g = await mapsTool("geocode", { query: /駅|バス|前$/.test(name) ? name : `${name}駅`, limit: 1 });
      const hit = (g.photon ?? [])[0] ?? (g.gsi ?? [])[0];
      if (hit && Number.isFinite(hit.lat)) {
        const p = { name, lat: Number(hit.lat), lon: Number(hit.lon) };
        known.set(k, p);
        return p;
      }
    } catch {
      // unknown station: the leg is skipped below
    }
    return null;
  };

  const viaNavi = rides.some((l) => l.mode === "BUS") || legs.some((l) => l.mode === "BICYCLE");
  const res: Json = viaNavi
    ? await mapsTool("navi_route", {
        from_lat: start.lat, from_lon: start.lon, to_lat: end.lat, to_lon: end.lon, time_iso: time, search,
        mode: legs.some((l) => l.mode === "BICYCLE") ? "bicycle" : "bus", limit: 5,
      })
    : await mapsTool("jre_route", { from_station: firstRide.from.name, to_station: lastRide.to.name, time_iso: time, search, limit: 5 });

  // Turn every result into raw legs first (cheap: names and times, station coordinates from what we
  // know or a geocode), order them, then build only the ones shown, in parallel.
  type Cand = { raw: Json[]; r: Json; o: RouteOption };
  const cands: Cand[] = [];
  for (const r of (res.routes ?? []).slice(0, 5)) {
    const raw: Json[] = [];
    for (const g of r.legs ?? []) {
      const walk = g.mode === "walk" || g.line === "徒歩";
      const fromName = g.from === "出発地" ? start.name : g.from;
      const toName = g.to === "目的地" ? end.name : g.to;
      const [f, t] = await Promise.all([g.from === "出発地" ? start : where(String(fromName)), g.to === "目的地" ? end : where(String(toName))]);
      if (!f || !t) continue;
      const line = String(g.line ?? "");
      raw.push({
        mode: walk ? "WALK" : g.mode === "bicycle" ? "BICYCLE" : g.mode === "bus" || /バス/.test(line) ? "BUS" : /地下鉄|メトロ|都営(?!バス)|大江戸|浅草線|三田線|新宿線/.test(line) ? "SUBWAY" : "RAIL",
        line: walk ? undefined : line,
        headsign: g.bound_for,
        platform: g.platform,
        platform_to: g.arrival_platform,
        from: f,
        to: t,
        depart: g.depart,
        arrive: g.arrive,
        minutes: g.minutes,
        stop_count: typeof g.stops === "number" ? g.stops : undefined,
        congestion: g.congestion,
        cars: g.cars,
        car_for: g.car_for,
        exit: walk ? undefined : exits.get(`${key(String(toName))}|${lineKey(line)}`),
      });
    }
    if (!raw.length) continue;
    // Keep the walks from the real start and to the real destination.
    if (raw[0].mode !== "WALK" && isMove(legs[0].mode)) raw.unshift({ mode: "WALK", from: start, to: raw[0].from });
    if (raw[raw.length - 1].mode !== "WALK" && isMove(legs[legs.length - 1].mode)) raw.push({ mode: "WALK", from: raw[raw.length - 1].to, to: end });
    cands.push({ raw, r, o: { legs: raw as Leg[], depart: raw.find((x) => !isMove(String(x.mode)))?.depart } });
  }
  const pickOrder = order(cands.map((c) => c.o), search, rides).slice(0, 3);
  const chosen = pickOrder.map((o) => cands.find((c) => c.o === o) as Cand);
  return Promise.all(
    chosen.map(async ({ raw, r }) => {
      const opt = await assembledOption(raw);
      if (Number(r.fare_ic) > 0) opt.fare = Math.round(Number(r.fare_ic));
      const cash = Number(r.fare_cash ?? r.fare_ticket);
      if (cash > 0) opt.fare_cash = Math.round(cash);
      if (r.commuter_pass && typeof r.commuter_pass === "object") opt.commuter_pass = r.commuter_pass;
      return opt;
    }),
  );
}

// The option to show first: the earliest departure for a forward search, the latest one (the train
// just before) for a backward search.
// "The next train" means the same lines first: an option riding the same sequence of lines as
// the one on screen wins over a different routing that happens to leave a minute later.
function order(opts: RouteOption[], search: string, was: Leg[] = []): RouteOption[] {
  const d = (o: RouteOption) => timeMs(o.legs.find((l) => !isMove(l.mode))?.depart ?? o.depart);
  const sig = (ls: Leg[]) => ls.filter((l) => !isMove(l.mode)).map((l) => lineCore(String(l.line ?? ""))).join(">");
  const same = (o: RouteOption) => (was.length && sig(o.legs) === sig(was) ? 0 : 1);
  return [...opts].sort((a, b) => same(a) - same(b) || (search === "arrival" ? d(b) - d(a) : d(a) - d(b)));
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

async function savedApi(req: Request, id?: string): Promise<Response> {
  if (req.method === "GET") return json(saved);
  if (req.method === "POST") {
    const b = await body(req);
    if (!okPoint(b) || !String(b.name ?? "").trim()) return json({ error: "name, lat and lon are required" }, 400);
    // The same spot twice is one entry.
    saved = saved.filter((x) => !(Math.abs(x.lat - Number(b.lat)) < 1e-4 && Math.abs(x.lon - Number(b.lon)) < 1e-4));
    const item: Saved = {
      id: randomUUID().slice(0, 8), name: String(b.name).slice(0, 80), lat: Number(b.lat), lon: Number(b.lon),
      note: b.note ? String(b.note).slice(0, 120) : undefined, url: httpUrl(b.url), category: b.category ? String(b.category).slice(0, 30) : undefined, at: Date.now(),
    };
    saved.push(item);
    if (saved.length > 500) saved = saved.slice(-500);
    saveSaved();
    return json(item, 201);
  }
  if (req.method === "DELETE" && id) {
    saved = saved.filter((x) => x.id !== id);
    saveSaved();
    return json({ ok: true });
  }
  return json({ error: "not found" }, 404);
}

async function api(req: Request, path: string[]): Promise<Response> {
  const m = req.method;
  if (path.length === 1 && m === "GET") {
    const q = (new URL(req.url).searchParams.get("q") ?? "").trim().slice(0, 80);
    const all = [...sessions.values()].sort((a, b) => b.updatedAt - a.updatedAt);
    if (!q) return json(all.map(meta));
    return json(all.flatMap((x) => { const hit = searchHit(x, q); return hit == null ? [] : [{ ...meta(x), hit }]; }));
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
  if (action === "" && m === "PATCH") {
    const b = await body(req);
    if (typeof b.title === "string" && b.title.trim()) s.title = b.title.trim().slice(0, 60);
    if (typeof b.pinned === "boolean") s.pinned = b.pinned;
    const keep = s.updatedAt;
    save(s);
    s.updatedAt = keep; // renaming or pinning does not move a chat to the top
    writeFileSync(join(SESSIONS_DIR, `${s.id}.json`), JSON.stringify(s), { mode: 0o600 });
    return json(meta(s));
  }
  if (action === "" && m === "DELETE") {
    liveOf(s.id).proc?.kill();
    sessions.delete(s.id);
    live.delete(s.id);
    rmSync(join(SESSIONS_DIR, `${s.id}.json`), { force: true });
    for (const it of s.log) {
      if (it.kind === "user") for (const im of it.images ?? []) rmSync(join(IMAGES_DIR, im), { force: true });
      if (it.kind === "media") for (const im of it.items) if (im.id) rmSync(join(IMAGES_DIR, im.id), { force: true });
    }
    return json({ ok: true });
  }
  if (action === "events" && m === "GET") return sse(s);
  if (action === "messages" && m === "POST") {
    const b = await body(req);
    const rawImages: Json[] = Array.isArray(b.images) ? b.images : [];
    const lang = b.lang === "en" ? "en" : "ja";
    const text = String(b.text ?? "").trim() || (rawImages.length ? (lang === "en" ? "Tell me about this photo." : "この写真について教えて") : "");
    if (!text) return json({ error: "empty" }, 400);
    if (rawImages.length > MAX_IMAGES) return json({ error: `at most ${MAX_IMAGES} photos` }, 400);
    const decoded: { buf: Buffer; mime: string }[] = [];
    for (const im of rawImages) {
      const mime = String(im?.mime ?? "");
      if (!/^image\/(jpeg|png|webp|gif)$/.test(mime)) return json({ error: "photos must be jpeg/png/webp/gif" }, 400);
      const buf = Buffer.from(String(im?.data ?? ""), "base64");
      if (!buf.length || buf.length > MAX_IMAGE_BYTES) return json({ error: "photo too large" }, 400);
      decoded.push({ buf, mime });
    }
    if (text.length > 8000) return json({ error: "too long" }, 400);
    if (running(s.id)) return json({ error: "busy" }, 409);
    const busy = [...live.values()].filter((x) => x.proc).length;
    if (busy >= MAX_RUNS) return json({ error: "too many running chats" }, 429);
    if (b.context) s.view = b.context;
    if (!s.log.some((i) => i.kind === "user")) s.title = text.replace(/\s+/g, " ").slice(0, 40);
    const imgs: Img[] = [];
    const ids: string[] = [];
    for (const d of decoded) {
      const id = `${randomUUID()}.${d.mime.split("/")[1].replace("jpeg", "jpg")}`;
      const path = join(IMAGES_DIR, id);
      writeFileSync(path, d.buf, { mode: 0o600 });
      imgs.push({ path, mime: d.mime });
      ids.push(id);
    }
    push(s, { kind: "user", text, ...(ids.length ? { images: ids } : {}), at: Date.now() });
    save(s);
    s.lang = lang;
    // Reply in the language the message is written in, whatever the page language: any kana or
    // kanji means Japanese, otherwise Latin letters mean English, otherwise follow the page.
    s.reply = /[\u3040-\u30ff\u3400-\u9fff]/.test(text) ? "ja" : /[A-Za-z]/.test(text) ? "en" : lang;
    startRun(s, contextLine(b.context) + text, imgs);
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
  if (action === "planchange" && path[3] && m === "POST") {
    const it = s.log.find((x) => x.kind === "planchange" && x.id === path[3]) as Extract<LogItem, { kind: "planchange" }> | undefined;
    if (!it) return json({ error: "no such change" }, 404);
    if (it.status !== "pending") return json({ status: it.status });
    const apply = (await body(req)).apply === true;
    if (apply) {
      const pl = s.layers.find((l) => l.id === it.plan);
      if (!pl) return json({ error: "the plan is no longer on the map" }, 409);
      pl.data = it.next.places;
      pl.title = it.title || pl.title;
      emit(s.id, { type: "layer_update", layer: pl });
      const rl = s.layers.find((l) => l.type === "route" && l.data.itineraryOf === pl.id);
      if (rl) { rl.data = { ...it.next.route, itineraryOf: pl.id }; emit(s.id, { type: "layer_update", layer: rl }); }
    }
    it.status = apply ? "applied" : "dismissed";
    save(s);
    emit(s.id, { type: "planchange", id: it.id, status: it.status });
    return json({ status: it.status });
  }
  if (action === "layers" && path[3] && path[4] === "retime" && m === "POST") {
    const l = s.layers.find((x) => x.id === path[3]);
    if (!l || l.type !== "route" || l.data.mode !== "transit") return json({ error: "not a transit route" }, 400);
    const b = await body(req);
    try {
      const out = await retime(l, { time: typeof b.time === "string" ? b.time : undefined, step: Number(b.step) === -1 ? -1 : Number(b.step) === 1 ? 1 : 0 });
      if (!out.length) return json({ error: "no train found" }, 404);
      out.forEach((o) => stitch(o));
      l.data.options = out;
      l.data.selected = 0;
      save(s);
      emit(s.id, { type: "layer_update", layer: l });
      return json({ ok: true, depart: out[0].depart });
    } catch (e) {
      return json({ error: String((e as Error).message) }, 502);
    }
  }
  if (action === "layers" && path[3] && m === "POST") {
    const l = s.layers.find((x) => x.id === path[3]);
    const n = Math.floor(Number((await body(req)).selected));
    if (!l || l.type !== "route" || !(n >= 0 && n < (l.data.options?.length ?? 0))) return json({ error: "bad option" }, 400);
    l.data.selected = n;
    save(s);
    emit(s.id, { type: "layer_update", layer: l });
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

// Remote pictures go through here so the browser never talks to the image host (no referrer, no
// hotlink blocks, the viewer's address stays home). Agent-chosen URLs are untrusted: only public
// http(s) hosts (every resolved address checked, redirects re-checked), only image types, size-capped,
// and cached on disk by URL hash.
function privateAddr(ip: string): boolean {
  if (isIP(ip) === 6) {
    // Only global unicast (2000::/3) is public. Everything else is refused, which also covers
    // IPv4-mapped forms like [::ffff:127.0.0.1] (URL normalises it to ::ffff:7f00:1), loopback,
    // unique-local, link-local and NAT64. Inside 2000::/3, 6to4 (2002::/16) and Teredo
    // (2001::/32) embed an IPv4 address, and 2001:db8::/32 is documentation: refused too.
    const v = ip.toLowerCase();
    const first = Number.parseInt(v.split(":")[0] || "0", 16);
    if (!(first >= 0x2000 && first <= 0x3fff)) return true;
    return v.startsWith("2002:") || /^2001:0?:/.test(v) || v.startsWith("2001:db8:");
  }
  const [a, b] = ip.split(".").map(Number);
  return (
    !(a >= 0 && a <= 255) || a === 0 || a === 10 || a === 127 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) || (a === 192 && b === 0) || (a === 100 && b >= 64 && b <= 127) || (a === 198 && (b === 18 || b === 19)) || a >= 224
  );
}
async function publicUrl(raw: string): Promise<URL | null> {
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    return null;
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") return null;
  if (u.username || u.password) return null;
  const host = u.hostname.replace(/^\[|\]$/g, "");
  try {
    const addrs = isIP(host) ? [{ address: host }] : await lookup(host, { all: true });
    if (!addrs.length || addrs.some((x) => privateAddr(x.address))) return null;
  } catch {
    return null;
  }
  return u;
}
// SVG can carry script; it is only ever served as a picture, never as a document.
function imageHeaders(type: string): Record<string, string> {
  return {
    "Content-Type": type,
    "Cache-Control": "private, max-age=86400",
    "X-Content-Type-Options": "nosniff",
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; sandbox",
  };
}
// Wikimedia only renders thumbnails at its standard widths and answers 400 to others (agents like
// to "upsize" a 330px thumb to 800px). Snap the width to the nearest allowed step.
function wikimediaThumb(raw: string): string {
  const m = raw.match(/^(https:\/\/upload\.wikimedia\.org\/wikipedia\/[^/]+\/thumb\/.+\/)(\d+)px-([^/]+)$/);
  if (!m) return raw;
  const steps = [120, 250, 330, 500, 960, 1280, 1920];
  const want = Number(m[2]);
  const w = steps.find((x) => x >= want) ?? 1920;
  return `${m[1]}${w}px-${m[3]}`;
}

async function proxyImage(raw: string): Promise<Response> {
  const key = createHash("sha256").update(raw).digest("hex").slice(0, 40);
  const file = join(PROXY_DIR, key);
  if (existsSync(file) && existsSync(`${file}.type`)) {
    const type = readFileSync(`${file}.type`, "utf8");
    return new Response(Bun.file(file), { headers: imageHeaders(type) });
  }
  const first = await fetchImage(wikimediaThumb(raw), file);
  if (first.ok || !/upload\.wikimedia\.org\/.+\/thumb\//.test(raw)) return first;
  // A Wikimedia thumbnail it will not render (rate limit, odd width): fall back to the original file.
  return fetchImage(raw.replace(/\/thumb\/(.+)\/[^/]+$/, "/$1"), file);
}

// Fetched with curl rather than Bun's fetch: Wikimedia answers 429 to Bun's client however it is
// dressed up, while curl gets the picture. Every hop is re-checked by publicUrl and pinned to the
// address that check saw (--resolve), so a redirect or a DNS change cannot reach a private host.
const PROXY_UA = "Mozilla/5.0 (compatible; map-chat/1.0; personal image proxy)";
async function fetchImage(url: string, cacheAs?: string): Promise<Response> {
  const file = cacheAs ?? join(PROXY_DIR, createHash("sha256").update(url).digest("hex").slice(0, 40));
  let current = url;
  let retried = false;
  for (let hop = 0; hop < 5; hop++) {
    const u = await publicUrl(current);
    if (!u) return new Response("blocked\n", { status: 403 });
    const host = u.hostname.replace(/^\[|\]$/g, "");
    const port = u.port || (u.protocol === "https:" ? "443" : "80");
    let ip = host;
    if (!isIP(host)) {
      try {
        ip = (await lookup(host)).address;
      } catch {
        return new Response("dns failed\n", { status: 502 });
      }
    }
    const tmp = `${file}.part`;
    const proc = Bun.spawn(
      [
        "/usr/bin/curl", "-sS", "--proto", "=http,https", "--max-redirs", "0", "-m", "12",
        "--max-filesize", String(PROXY_MAX_BYTES), "-A", PROXY_UA, "-H", "Accept: image/avif,image/webp,image/*,*/*;q=0.5",
        "--resolve", `${host}:${port}:${isIP(ip) === 6 ? `[${ip}]` : ip}`,
        "-o", tmp, "-w", "%{http_code}\t%{content_type}\t%{redirect_url}", u.href,
      ],
      { stdout: "pipe", stderr: "pipe" },
    );
    const out = (await new Response(proc.stdout).text()).trim();
    await proc.exited;
    const [codeS, ctype = "", redirect = ""] = out.split("\t");
    const code = Number(codeS);
    if (code >= 300 && code < 400 && redirect) {
      rmSync(tmp, { force: true });
      current = redirect;
      continue;
    }
    if (code === 429 && !retried) {
      rmSync(tmp, { force: true });
      retried = true;
      await Bun.sleep(3000);
      continue;
    }
    const type = ctype.split(";")[0].trim().toLowerCase();
    if (code !== 200 || !/^image\/(png|jpeg|jpg|webp|gif|avif|svg\+xml)$/.test(type) || !existsSync(tmp)) {
      rmSync(tmp, { force: true });
      return new Response(`upstream ${code || "error"}\n`, { status: code === 429 ? 429 : 415 });
    }
    renameSync(tmp, file);
    writeFileSync(`${file}.type`, type, { mode: 0o600 });
    return new Response(Bun.file(file), { headers: imageHeaders(type) });
  }
  return new Response("too many redirects\n", { status: 508 });
}

// --- Dawarich: where the user is and has been ------------------------------------------------
// The self-hosted Dawarich (track.gapul.net) behind the same bearer token as its MCP entry. The page
// shows the latest point as "here" (works where the browser has no location, like a desktop) and
// draws the track and stays of a day or a week; the agent reads the same history through the MCP.
function dwBase(): { origin: string; auth: string } | null {
  const d = claudeDawarich();
  const auth = d?.headers?.Authorization;
  if (!d?.url || typeof auth !== "string") return null;
  return { origin: new URL(d.url).origin, auth };
}
async function dwGet(path: string): Promise<{ body: Json; pages: number }> {
  const b = dwBase();
  if (!b) throw new Error("dawarich not configured");
  const r = await fetch(`${b.origin}${path}`, { headers: { Authorization: b.auth, Accept: "application/json" }, signal: AbortSignal.timeout(20000) });
  if (!r.ok) throw new Error(`dawarich ${r.status}`);
  return { body: await r.json(), pages: Number(r.headers.get("x-total-pages") ?? 1) || 1 };
}
let hereCache: { at: number; body: Json } | null = null;
async function dwHere(): Promise<Response> {
  try {
    if (!hereCache || Date.now() - hereCache.at > 30000) {
      const now = new Date();
      const q = new URLSearchParams({ start_at: new Date(now.getTime() - 24 * 3600e3).toISOString(), end_at: now.toISOString(), per_page: "1", order: "desc" });
      const { body } = await dwGet(`/api/v1/points?${q}`);
      const p = (body ?? [])[0];
      hereCache = { at: Date.now(), body: p ? { lat: Number(p.latitude), lon: Number(p.longitude), at: new Date(Number(p.timestamp) * 1000).toISOString(), accuracy: p.accuracy ?? null } : null };
    }
    return hereCache.body ? json(hereCache.body) : json({ error: "no recent point" }, 404);
  } catch (e) {
    return json({ error: String((e as Error).message) }, 502);
  }
}
// JST day bounds for "today", "yesterday" or the last 7 days.
function dwRange(range: string): { start: string; end: string; minGap: number } {
  const jstNow = new Date(Date.now() + 9 * 3600e3);
  const day = (d: Date) => d.toISOString().slice(0, 10);
  const today = day(jstNow);
  const yest = day(new Date(jstNow.getTime() - 86400e3));
  if (range === "yesterday") return { start: `${yest}T00:00:00+09:00`, end: `${yest}T23:59:59+09:00`, minGap: 12 };
  if (range === "week") return { start: `${day(new Date(jstNow.getTime() - 6 * 86400e3))}T00:00:00+09:00`, end: `${today}T23:59:59+09:00`, minGap: 40 };
  return { start: `${today}T00:00:00+09:00`, end: `${today}T23:59:59+09:00`, minGap: 12 };
}
const trackCache = new Map<string, { at: number; body: Json }>();
const dayCache = new Map<string, { at: number; pts: Json[] }>();
// Past days are fetched once in the background (now and twice a day), so the week view opens fast.
async function dwWarmDays() {
  for (let i = 1; i <= 6; i++) {
    try { await dwDayPoints(new Date(Date.now() + 9 * 3600e3 - i * 86400e3).toISOString().slice(0, 10)); } catch { return; }
  }
}
setTimeout(dwWarmDays, 20000);
setInterval(dwWarmDays, 11 * 3600e3);
async function dwDayPoints(day: string): Promise<Json[]> {
  const isToday = day === new Date(Date.now() + 9 * 3600e3).toISOString().slice(0, 10);
  const hit = dayCache.get(day);
  if (hit && Date.now() - hit.at < (isToday ? 120000 : 12 * 3600e3)) return hit.pts;
  const q = (page: number) => `/api/v1/points?${new URLSearchParams({ start_at: `${day}T00:00:00+09:00`, end_at: `${day}T23:59:59+09:00`, per_page: "1000", page: String(page), order: "asc" })}`;
  const first = await dwGet(q(1));
  const pages = Math.min(first.pages, 40);
  const rest: Json[][] = [];
  for (let i = 2; i <= pages; i += 8) {
    rest.push(...(await Promise.all(Array.from({ length: Math.min(8, pages - i + 1) }, (_, k) => dwGet(q(i + k)).then((r) => r.body)))));
  }
  // Keep only what the track needs, so a week of days stays small in memory.
  const pts = [first.body, ...rest].flat()
    .filter((p: Json) => !p.anomaly && (p.accuracy == null || p.accuracy <= 80))
    .map((p: Json) => ({ latitude: Number(p.latitude), longitude: Number(p.longitude), timestamp: Number(p.timestamp) }));
  dayCache.set(day, { at: Date.now(), pts });
  for (const k of dayCache.keys()) if (k < new Date(Date.now() - 8 * 86400e3).toISOString().slice(0, 10)) dayCache.delete(k);
  return pts;
}
async function dwTrack(url: URL): Promise<Response> {
  const range = ["today", "yesterday", "week"].includes(String(url.searchParams.get("range"))) ? String(url.searchParams.get("range")) : "today";
  const hit = trackCache.get(range);
  // Past days do not change; today and the week (which includes today) refresh every two minutes.
  if (hit && (range === "yesterday" ? Date.now() - hit.at < 6 * 3600e3 : Date.now() - hit.at < 120000)) return json(hit.body);
  try {
    const { start, end, minGap } = dwRange(range);
    // Points are fetched one JST day at a time; past days are kept, so the week costs about one day.
    const days: string[] = [];
    for (let t = Date.parse(start); t <= Date.parse(end); t += 86400e3) days.push(new Date(t + 9 * 3600e3).toISOString().slice(0, 10));
    const pts: Json[] = [];
    for (const d of days) pts.push(...(await dwDayPoints(d))); // one day at a time: Dawarich fails under more load
    // Thin to one point per minGap metres, and break the line where recording stopped or jumped.
    const R = 6371000, rad = Math.PI / 180;
    const dist = (a: Json, b: Json) => {
      const x = (Number(b.longitude) - Number(a.longitude)) * rad * Math.cos(((Number(a.latitude) + Number(b.latitude)) / 2) * rad);
      const y = (Number(b.latitude) - Number(a.latitude)) * rad;
      return Math.hypot(x, y) * R;
    };
    const segments: number[][][] = [];
    let seg: number[][] = [], last: Json = null;
    for (const p of pts) {
      if (last) {
        const gap = Number(p.timestamp) - Number(last.timestamp), d = dist(last, p);
        // A long pause, or a jump with nothing recorded in between (subway, tunnel): leave a gap, not a straight line.
        if (gap > 15 * 60 || d > 1500) { if (seg.length > 1) segments.push(seg); seg = []; last = null; }
        else if (d < minGap) continue;
      }
      seg.push([Math.round(Number(p.longitude) * 1e5) / 1e5, Math.round(Number(p.latitude) * 1e5) / 1e5]);
      last = p;
    }
    if (seg.length > 1) segments.push(seg);
    let visits: Json[] = [];
    try {
      const v = await dwGet(`/api/v1/visits?${new URLSearchParams({ start_at: start, end_at: end })}`);
      visits = (v.body ?? []).map((x: Json) => ({
        name: x.display_name ?? x.name ?? x.place?.name,
        lat: Number(x.place?.latitude ?? x.latitude), lon: Number(x.place?.longitude ?? x.longitude),
        started_at: x.started_at, ended_at: x.ended_at, minutes: x.duration ?? null,
      })).filter((x: Json) => Number.isFinite(x.lat) && Number.isFinite(x.lon));
    } catch {
      // the track alone is still useful
    }
    const body = { range, points: pts.length, segments, visits };
    trackCache.set(range, { at: Date.now(), body });
    return json(body);
  } catch (e) {
    return json({ error: String((e as Error).message) }, 502);
  }
}

// A short name for a pin the user drops: the place photon knows, else the nearest address.
async function revgeo(url: URL): Promise<Response> {
  const lat = Number(url.searchParams.get("lat"));
  const lon = Number(url.searchParams.get("lon"));
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return json({ error: "lat/lon" }, 400);
  try {
    const r = await fetch(MAPS_MCP, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "reverse_geocode", arguments: { lat, lon } } }),
      signal: AbortSignal.timeout(8000),
    });
    const res: Json = await r.json();
    const d: Json = JSON.parse(res?.result?.content?.[0]?.text ?? "{}");
    const ph = d.photon ?? {};
    const address = d.nearest_address?.address ?? [ph.city, ph.street].filter(Boolean).join("");
    const short = String(address).replace(/^(東京都|北海道|(京都|大阪)府|.{2,3}県)/, "");
    // Only landmarks name a pin by themselves; anything else (a shop, a toilet) reads better as the area.
    const landmark = /(駅|公園|庭園|神社|神宮|寺|院|城|タワー|ツリー|美術館|博物館|図書館|大学|学校|病院|ホテル|ホール|ドーム|スタジアム|空港|港|橋|広場|市場|動物園|水族館|劇場|センター)$/;
    const area = [ph.city, ph.street].filter(Boolean).join("") || short;
    const name = ph.name && landmark.test(ph.name) ? ph.name : area;
    return json({ name: name || null, address: address || null });
  } catch (e) {
    return json({ name: null, error: String((e as Error).message) }, 502);
  }
}

// launchd (rebuilds, kickstart) stops us with SIGTERM: stop the agents too and leave the
// interrupted turns marked, instead of orphaning claude / codex processes that keep spending.
for (const sig of ["SIGTERM", "SIGINT"] as const) {
  process.on(sig, () => {
    for (const [id, l] of live) {
      if (!l.proc) continue;
      l.proc.kill();
      const s = sessions.get(id);
      if (s && closeInterrupted(s)) save(s);
    }
    process.exit(0);
  });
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
    // Add-to-home-screen: the manifest and its icons (behind Authelia like the page itself).
    if (url.pathname === "/manifest.webmanifest" && req.method === "GET") {
      return new Response(
        JSON.stringify({
          name: "Map Chat",
          short_name: "Map Chat",
          start_url: "./",
          scope: "./",
          display: "standalone",
          background_color: "#f6f6f3",
          theme_color: "#2f6fdf",
          icons: [
            { src: "icon-180.png", sizes: "180x180", type: "image/png" },
            { src: "icon-512.png", sizes: "512x512", type: "image/png", purpose: "any maskable" },
          ],
        }),
        { headers: { "Content-Type": "application/manifest+json", "Cache-Control": "no-cache" } },
      );
    }
    if ((url.pathname === "/icon-180.png" || url.pathname === "/icon-512.png") && req.method === "GET") {
      return new Response(Bun.file(join(import.meta.dir, url.pathname.slice(1))), {
        headers: { "Content-Type": "image/png", "Cache-Control": "public, max-age=604800" },
      });
    }
    if (url.pathname === "/" && req.method === "GET") {
      return new Response(Bun.file(PAGE_PATH), {
        headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-cache" },
      });
    }
    if (url.pathname === "/api/img" && req.method === "GET") return proxyImage(url.searchParams.get("u") ?? "");
    const img = url.pathname.match(/^\/api\/images\/([0-9a-f-]{36}\.(?:jpg|png|webp|gif))$/);
    if (img && req.method === "GET") {
      const f = Bun.file(join(IMAGES_DIR, img[1]));
      if (!(await f.exists())) return new Response("not found\n", { status: 404 });
      return new Response(f, { headers: { "Cache-Control": "private, max-age=31536000, immutable" } });
    }
    if (url.pathname === "/api/revgeo" && req.method === "GET") return revgeo(url);
    if (url.pathname === "/api/here" && req.method === "GET") return dwHere();
    if (url.pathname === "/api/track" && req.method === "GET") return dwTrack(url);
    const parts = url.pathname.split("/").filter(Boolean);
    if (parts[0] === "api" && parts[1] === "saved") return savedApi(req, parts[2]);
    if (parts[0] === "api" && parts[1] === "calendar") return calendarApi(req, parts.slice(2));
    if (url.pathname === "/api/transcribe" && req.method === "POST") return transcribeApi(req, url);
    if (url.pathname === "/api/directions" && req.method === "POST") return directionsApi(req);
    if (url.pathname === "/api/mapkit-token" && req.method === "GET") return mapkitToken(req);
    // Panoramax coverage tiles, passed through so the browser only talks to this server.
    const tile = url.pathname.match(/^\/api\/pmx-tiles\/(\d{1,2})\/(\d{1,6})\/(\d{1,6})$/);
    if (tile && req.method === "GET") {
      try {
        const r = await fetch(`https://api.panoramax.xyz/api/map/${tile[1]}/${tile[2]}/${tile[3]}.mvt`, { headers: { "User-Agent": "map-chat (personal)" }, signal: AbortSignal.timeout(10000) });
        return new Response(r.ok ? await r.arrayBuffer() : null, { status: r.ok ? 200 : r.status === 404 ? 204 : 502, headers: { "Content-Type": "application/vnd.mapbox-vector-tile", "Cache-Control": "public, max-age=86400" } });
      } catch {
        return new Response(null, { status: 502 });
      }
    }
    if (url.pathname === "/api/street" && req.method === "GET") {
      const lat = Number(url.searchParams.get("lat")), lon = Number(url.searchParams.get("lon"));
      if (!Number.isFinite(lat) || !Number.isFinite(lon)) return json({ error: "lat and lon" }, 400);
      return json(await streetPics(lat, lon, Math.min(300, Math.max(20, Number(url.searchParams.get("r")) || 80))));
    }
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
