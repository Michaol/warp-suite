export interface Env {
  ASSETS?: R2Bucket;
}

export interface IpResponse {
  ip: string;
  city: string;
  region: string;
  country: string;
  country_code: string;
  emoji: string;
  emoji_unicode: string;
  loc: string;
  isp: string;
  asn: string;
  timezone: string;
  warp: "on" | "plus" | "off";
  source: string;
}

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type",
};

const UPSTREAM_TIMEOUT_MS = 3000;
const USER_AGENT = "warp-suite/1.0";

function isValidAssetName(name: string): boolean {
  return Boolean(name) && !name.includes("..") && /^[A-Za-z0-9._-]+$/.test(name);
}

function safeDecodeURIComponent(value: string): string | null {
  try {
    return decodeURIComponent(value);
  } catch {
    return null;
  }
}

function normalizeEtag(tag: string): string {
  return tag.trim().replace(/^W\//i, "");
}

function etagMatches(ifNoneMatch: string | null, currentEtag: string): boolean {
  if (!ifNoneMatch) return false;
  const target = normalizeEtag(currentEtag);
  for (const part of ifNoneMatch.split(",")) {
    const candidate = part.trim();
    if (candidate === "*" || normalizeEtag(candidate) === target) {
      return true;
    }
  }
  return false;
}

function getDefaultCache(): Cache | null {
  if (typeof caches !== "undefined" && "default" in caches) {
    return (caches as unknown as { default: Cache }).default;
  }
  return null;
}

async function serveR2Asset(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  key: string,
  contentType: string,
  cacheControl: string,
  start: number,
): Promise<Response> {
  if (!env.ASSETS) {
    return jsonResponse({ error: "R2 ASSETS binding not configured" }, 503, request.method);
  }

  const edgeCache = request.method === "GET" ? getDefaultCache() : null;
  if (edgeCache) {
    const cached = await edgeCache.match(request);
    if (cached) {
      const cachedEtag = cached.headers.get("ETag");
      if (cachedEtag && etagMatches(request.headers.get("If-None-Match"), cachedEtag)) {
        return new Response(null, { status: 304, headers: cached.headers });
      }
      return cached;
    }
  }

  const obj = request.method === "HEAD" ? await env.ASSETS.head(key) : await env.ASSETS.get(key);
  if (!obj) {
    console.log(
      JSON.stringify({
        event: "asset_serve",
        key,
        method: request.method,
        status: 404,
        latency_ms: Date.now() - start,
      }),
    );
    return jsonResponse({ error: "Asset Not Found" }, 404, request.method);
  }

  const headers = new Headers(CORS_HEADERS);
  headers.set("Content-Type", contentType);
  headers.set("Cache-Control", cacheControl);
  if (obj.httpEtag) {
    headers.set("ETag", obj.httpEtag);
    if (etagMatches(request.headers.get("If-None-Match"), obj.httpEtag)) {
      console.log(
        JSON.stringify({
          event: "asset_serve",
          key,
          method: request.method,
          status: 304,
          latency_ms: Date.now() - start,
        }),
      );
      return new Response(null, { status: 304, headers });
    }
  }
  if (typeof obj.size === "number") {
    headers.set("Content-Length", String(obj.size));
  }

  console.log(
    JSON.stringify({
      event: "asset_serve",
      key,
      method: request.method,
      status: 200,
      size: obj.size,
      latency_ms: Date.now() - start,
    }),
  );

  if (request.method === "HEAD" || !("body" in obj)) {
    return new Response(null, { status: 200, headers });
  }
  const response = new Response((obj as R2ObjectBody).body, { status: 200, headers });
  if (edgeCache && typeof ctx?.waitUntil === "function") {
    ctx.waitUntil(edgeCache.put(request, response.clone()));
  }
  return response;
}

function jsonResponse(body: unknown, status = 200, method = "GET"): Response {
  const text = `${JSON.stringify(body, null, 2)}\n`;
  const headers: Record<string, string> = {
    "Content-Type": "application/json;charset=UTF-8",
    "Cache-Control": "no-store",
    "Content-Length": String(new TextEncoder().encode(text).byteLength),
    ...CORS_HEADERS,
  };
  return new Response(method === "HEAD" ? null : text, { status, headers });
}

function isValidIPv4(ip: string): boolean {
  const parts = ip.split(".");
  if (parts.length !== 4) return false;
  for (const part of parts) {
    if (!/^(0|[1-9][0-9]{0,2})$/.test(part)) return false;
    const num = Number(part);
    if (num < 0 || num > 255) return false;
  }
  return true;
}

function isValidIPv6(ip: string): boolean {
  if (!ip || ip.length > 45 || !/^[0-9a-fA-F:.]+$/.test(ip)) return false;
  const doubleColonParts = ip.split("::");
  if (doubleColonParts.length > 2) return false;

  const parseSide = (side: string, allowIPv4Tail: boolean): number | null => {
    if (side === "") return 0;
    const groups = side.split(":");
    let count = 0;
    for (let i = 0; i < groups.length; i++) {
      const group = groups[i] ?? "";
      if (allowIPv4Tail && i === groups.length - 1 && group.includes(".")) {
        if (!isValidIPv4(group)) return null;
        count += 2;
      } else {
        if (!/^[0-9a-fA-F]{1,4}$/.test(group)) return null;
        count += 1;
      }
    }
    return count;
  };

  if (doubleColonParts.length === 2) {
    const left = parseSide(doubleColonParts[0] ?? "", false);
    const right = parseSide(doubleColonParts[1] ?? "", true);
    if (left === null || right === null) return false;
    return left + right < 8;
  }

  const total = parseSide(ip, true);
  return total === 8;
}

function isValidIp(ip: string): boolean {
  return isValidIPv4(ip) || isValidIPv6(ip);
}

function isCloudflareWarpIp(ip: string): boolean {
  if (isValidIPv4(ip)) {
    // Consumer WARP IPv4 egress range (104.28.0.0/16)
    return ip.startsWith("104.28.");
  }
  if (isValidIPv6(ip)) {
    // Consumer WARP IPv6 egress range (2a09:bac0::/29 => 2a09:bac0..2a09:bac7)
    const parts = ip.toLowerCase().split(":");
    if (parts.length >= 2 && parts[0] === "2a09") {
      const second = Number.parseInt(parts[1] ?? "", 16);
      if (!Number.isNaN(second) && (second & 0xfff8) === 0xbac0) {
        return true;
      }
    }
  }
  return false;
}

function countryCodeToEmoji(code: string): { emoji: string; emoji_unicode: string } {
  const upper = code.toUpperCase();
  if (!/^[A-Z]{2}$/.test(upper)) {
    return { emoji: "", emoji_unicode: "" };
  }
  const cp1 = 0x1f1e6 + (upper.charCodeAt(0) - 65);
  const cp2 = 0x1f1e6 + (upper.charCodeAt(1) - 65);
  return {
    emoji: String.fromCodePoint(cp1, cp2),
    emoji_unicode: `U+${cp1.toString(16).toUpperCase()} U+${cp2.toString(16).toUpperCase()}`,
  };
}

function formatCountryName(countryCode: string, lang: string | null): string {
  const upper = countryCode.toUpperCase();
  if (!upper) return "";
  if (!lang) return upper;
  try {
    const displayNames = new Intl.DisplayNames([lang], { type: "region" });
    return displayNames.of(upper) ?? upper;
  } catch {
    return upper;
  }
}

function normalizeAsn(raw: unknown): string {
  if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) {
    return `AS${raw}`;
  }
  if (typeof raw === "string") {
    const match = raw.match(/AS(\d+)/i) ?? raw.match(/^(\d+)$/);
    if (match?.[1]) return `AS${match[1]}`;
  }
  return "";
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function formatLoc(lat: unknown, lon: unknown): string {
  const latStr = typeof lat === "number" || typeof lat === "string" ? String(lat) : "";
  const lonStr = typeof lon === "number" || typeof lon === "string" ? String(lon) : "";
  return latStr && lonStr ? `${latStr},${lonStr}` : "";
}

function buildSelfResponse(request: Request, lang: string | null): IpResponse {
  const cf = request.cf;
  const ip = request.headers.get("CF-Connecting-IP") ?? "";
  const countryCode = typeof cf?.country === "string" ? cf.country.toUpperCase() : "";
  const { emoji, emoji_unicode } = countryCodeToEmoji(countryCode);
  const asnNum = typeof cf?.asn === "number" ? cf.asn : 0;

  // Conservative self-connection WARP detection.
  // For authoritative "on" vs "plus" distinction, scripts should also query
  // same-domain /cdn-cgi/trace (zero Worker invocations).
  const hasWarpHeader = Boolean(request.headers.get("cf-warp-tag-id"));
  const warp: "on" | "off" =
    hasWarpHeader || (asnNum === 13335 && isCloudflareWarpIp(ip)) ? "on" : "off";

  return {
    ip,
    city: asString(cf?.city),
    region: asString(cf?.region),
    country: formatCountryName(countryCode, lang),
    country_code: countryCode,
    emoji,
    emoji_unicode,
    loc: formatLoc(cf?.latitude, cf?.longitude),
    isp: asString(cf?.asOrganization),
    asn: normalizeAsn(asnNum),
    timezone: asString(cf?.timezone),
    warp,
    source: "cloudflare-edge",
  };
}

async function fetchJson(url: string): Promise<Record<string, unknown>> {
  const res = await fetch(url, {
    headers: {
      "User-Agent": USER_AGENT,
      Accept: "application/json",
    },
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });
  if (!res.ok) {
    throw new Error(`HTTP ${res.status}`);
  }
  const data: unknown = await res.json();
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    throw new Error("Invalid JSON object");
  }
  return data as Record<string, unknown>;
}

async function queryGeoJs(ip: string, lang: string | null): Promise<IpResponse> {
  const data = await fetchJson(`https://get.geojs.io/v1/ip/geo/${encodeURIComponent(ip)}.json`);
  const countryCode = asString(data.country_code).toUpperCase();
  const { emoji, emoji_unicode } = countryCodeToEmoji(countryCode);
  return {
    ip: asString(data.ip) || ip,
    city: asString(data.city),
    region: asString(data.region),
    country: formatCountryName(countryCode, lang),
    country_code: countryCode,
    emoji,
    emoji_unicode,
    loc: formatLoc(data.latitude, data.longitude),
    isp: asString(data.organization_name) || asString(data.organization),
    asn: normalizeAsn(data.asn),
    timezone: asString(data.timezone),
    warp: "off",
    source: "geojs.io",
  };
}

async function queryIpApi(ip: string, lang: string | null): Promise<IpResponse> {
  const fields = "status,message,countryCode,regionName,city,lat,lon,timezone,isp,as,query";
  const data = await fetchJson(
    `http://ip-api.com/json/${encodeURIComponent(ip)}?fields=${fields}`,
  );
  if (data.status !== "success") {
    throw new Error(asString(data.message) || "ip-api query failed");
  }
  const countryCode = asString(data.countryCode).toUpperCase();
  const { emoji, emoji_unicode } = countryCodeToEmoji(countryCode);
  return {
    ip: asString(data.query) || ip,
    city: asString(data.city),
    region: asString(data.regionName),
    country: formatCountryName(countryCode, lang),
    country_code: countryCode,
    emoji,
    emoji_unicode,
    loc: formatLoc(data.lat, data.lon),
    isp: asString(data.isp),
    asn: normalizeAsn(data.as),
    timezone: asString(data.timezone),
    warp: "off",
    source: "ip-api.com",
  };
}

async function queryIpSb(ip: string, lang: string | null): Promise<IpResponse> {
  const data = await fetchJson(`https://api.ip.sb/geoip/${encodeURIComponent(ip)}`);
  const countryCode = asString(data.country_code).toUpperCase();
  const { emoji, emoji_unicode } = countryCodeToEmoji(countryCode);
  return {
    ip: asString(data.ip) || ip,
    city: asString(data.city),
    region: asString(data.region),
    country: formatCountryName(countryCode, lang),
    country_code: countryCode,
    emoji,
    emoji_unicode,
    loc: formatLoc(data.latitude, data.longitude),
    isp: asString(data.isp) || asString(data.organization),
    asn: normalizeAsn(data.asn),
    timezone: asString(data.timezone),
    warp: "off",
    source: "ip.sb",
  };
}

async function lookupExternalIp(
  ip: string,
  lang: string | null,
): Promise<{ result?: IpResponse; errors: string[] }> {
  // Prefer HTTPS upstreams before plaintext http://ip-api.com last-resort fallback.
  const providers: Array<{ name: string; fn: () => Promise<IpResponse> }> = [
    { name: "geojs.io", fn: () => queryGeoJs(ip, lang) },
    { name: "ip.sb", fn: () => queryIpSb(ip, lang) },
    { name: "ip-api.com", fn: () => queryIpApi(ip, lang) },
  ];

  const errors: string[] = [];
  for (const provider of providers) {
    try {
      const result = await provider.fn();
      return { result, errors };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      errors.push(`${provider.name}: ${msg}`);
    }
  }
  return { errors };
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const start = Date.now();
    const url = new URL(request.url);
    const path = url.pathname;

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonResponse({ error: "Method Not Allowed" }, 405, request.method);
    }

    if (path === "/health") {
      return jsonResponse({ ok: true, service: "warp-suite", r2: Boolean(env.ASSETS) }, 200, request.method);
    }

    if (path === "/warp.sh") {
      return serveR2Asset(
        request,
        env,
        ctx,
        "scripts/warp.sh",
        "text/x-shellscript; charset=utf-8",
        "public, max-age=300",
        start,
      );
    }

    if (path === "/api.sh") {
      return serveR2Asset(
        request,
        env,
        ctx,
        "scripts/api.sh",
        "text/x-shellscript; charset=utf-8",
        "public, max-age=300",
        start,
      );
    }

    if (path.startsWith("/bin/")) {
      const rawName = safeDecodeURIComponent(path.slice("/bin/".length));
      if (!rawName || !isValidAssetName(rawName)) {
        return jsonResponse({ error: "Invalid asset name" }, 400, request.method);
      }
      const isText = rawName === "SHA256SUMS" || rawName === "VERSIONS.txt";
      return serveR2Asset(
        request,
        env,
        ctx,
        `bin/${rawName}`,
        isText ? "text/plain; charset=utf-8" : "application/octet-stream",
        isText ? "public, max-age=300" : "public, max-age=3600",
        start,
      );
    }

    const lang = url.searchParams.get("lang");

    if (path === "/" || path === "") {
      const payload = buildSelfResponse(request, lang);
      console.log(
        JSON.stringify({
          event: "ip_lookup",
          mode: "self",
          source: payload.source,
          warp: payload.warp,
          country_code: payload.country_code,
          latency_ms: Date.now() - start,
        }),
      );
      return jsonResponse(payload, 200, request.method);
    }

    const decoded = safeDecodeURIComponent(path.slice(1));
    const candidate = decoded ? decoded.replace(/\/+$/, "") : "";
    if (!candidate || candidate.includes("/") || !isValidIp(candidate)) {
      return jsonResponse(
        {
          error: "Invalid IP address",
          hint: "Use / for your own IP or /<ipv4-or-ipv6> to query a specific address.",
        },
        400,
        request.method,
      );
    }

    const { result, errors } = await lookupExternalIp(candidate, lang);
    if (result) {
      console.log(
        JSON.stringify({
          event: "ip_lookup",
          mode: "target",
          source: result.source,
          country_code: result.country_code,
          fallback_errors: errors.length,
          latency_ms: Date.now() - start,
        }),
      );
      return jsonResponse(result, 200, request.method);
    }

    console.log(
      JSON.stringify({
        event: "ip_lookup_failed",
        mode: "target",
        errors,
        latency_ms: Date.now() - start,
      }),
    );
    return jsonResponse(
      {
        error: "Upstream Lookup Failed",
        details: errors,
      },
      502,
      request.method,
    );
  },
} satisfies ExportedHandler<Env>;
