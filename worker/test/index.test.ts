import assert from "node:assert/strict";
import test from "node:test";
import worker, { type Env } from "../src/index.ts";

interface MockR2Record {
  body: string;
  httpEtag: string;
}

function createMockR2(records: Record<string, MockR2Record>): R2Bucket {
  const makeHead = (rec: MockR2Record) => ({
    key: "",
    version: "1",
    size: new TextEncoder().encode(rec.body).byteLength,
    etag: rec.httpEtag.replace(/^"|"$/g, ""),
    httpEtag: rec.httpEtag,
    checksums: {},
    uploaded: new Date(),
    storageClass: "Standard",
    writeHttpMetadata() {},
  });

  return {
    async head(key: string) {
      const rec = records[key];
      return rec ? makeHead(rec) : null;
    },
    async get(key: string) {
      const rec = records[key];
      if (!rec) return null;
      return {
        ...makeHead(rec),
        body: new Response(rec.body).body,
      };
    },
  } as unknown as R2Bucket;
}

const dummyCtx = {
  waitUntil() {},
  passThroughOnException() {},
} as unknown as ExecutionContext;

function makeRequest(
  url: string,
  init: RequestInit = {},
  cf?: Record<string, unknown>,
): Request {
  const req = new Request(url, init);
  if (cf) {
    Object.defineProperty(req, "cf", { value: cf, configurable: true });
  }
  return req;
}

test("GET/HEAD /health reports service status and R2 binding state", async () => {
  const resNoR2 = await worker.fetch(makeRequest("https://warp.example.com/health"), {}, dummyCtx);
  assert.equal(resNoR2.status, 200);
  const bodyNoR2 = (await resNoR2.json()) as { ok: boolean; service: string; r2: boolean };
  assert.deepEqual(bodyNoR2, { ok: true, service: "warp-suite", r2: false });

  const headHealth = await worker.fetch(
    makeRequest("https://warp.example.com/health", { method: "HEAD" }),
    {},
    dummyCtx,
  );
  assert.equal(headHealth.status, 200);
  assert.equal(await headHealth.text(), "");
  assert.ok(Number(headHealth.headers.get("Content-Length")) > 0);

  const env: Env = { ASSETS: createMockR2({}) };
  const resWithR2 = await worker.fetch(makeRequest("https://warp.example.com/health"), env, dummyCtx);
  const bodyWithR2 = (await resWithR2.json()) as { ok: boolean; service: string; r2: boolean };
  assert.deepEqual(bodyWithR2, { ok: true, service: "warp-suite", r2: true });
});

test("OPTIONS returns 204 CORS and POST returns 405 with Allow header", async () => {
  const opt = await worker.fetch(makeRequest("https://warp.example.com/", { method: "OPTIONS" }), {}, dummyCtx);
  assert.equal(opt.status, 204);
  assert.equal(opt.headers.get("Access-Control-Allow-Origin"), "*");

  const post = await worker.fetch(makeRequest("https://warp.example.com/", { method: "POST" }), {}, dummyCtx);
  assert.equal(post.status, 405);
  assert.equal(post.headers.get("Allow"), "GET, HEAD, OPTIONS");
});

test("GET/HEAD / reads native request.cf and detects IPv4/IPv6 WARP, header, XX, and NaN", async () => {
  const cfMock = {
    country: "US",
    city: "Los Angeles",
    region: "California",
    latitude: "34.05",
    longitude: "-118.24",
    asn: 13335,
    asOrganization: "Cloudflare, Inc.",
    timezone: "America/Los_Angeles",
  };
  const req = makeRequest(
    "https://warp.example.com/?lang=zh-CN",
    { headers: { "CF-Connecting-IP": "104.28.1.1" } },
    cfMock,
  );
  const res = await worker.fetch(req, {}, dummyCtx);
  assert.equal(res.status, 200);
  const data = (await res.json()) as Record<string, string>;
  assert.equal(data.ip, "104.28.1.1");
  assert.equal(data.warp, "on");
  assert.equal(data.source, "cloudflare-edge");
  assert.equal(data.country_code, "US");
  assert.equal(data.emoji, "🇺🇸");
  assert.ok((data.country ?? "").length > 0);

  const req6 = makeRequest(
    "https://warp.example.com/",
    { headers: { "CF-Connecting-IP": "2a09:bac0::1" } },
    { ...cfMock, country: "XX", latitude: Number.NaN, longitude: 0 },
  );
  const res6 = await worker.fetch(req6, {}, dummyCtx);
  const data6 = (await res6.json()) as Record<string, string>;
  assert.equal(data6.warp, "on");
  assert.equal(data6.emoji, "");
  assert.equal(data6.country, "");
  assert.equal(data6.loc, "");

  const reqNilLoc = makeRequest(
    "https://warp.example.com/",
    { headers: { "CF-Connecting-IP": "1.1.1.1" } },
    { ...cfMock, country: "AU", latitude: "nil", longitude: "nil" },
  );
  const dataNilLoc = (await (await worker.fetch(reqNilLoc, {}, dummyCtx)).json()) as Record<string, string>;
  assert.equal(dataNilLoc.loc, "");

  const reqHdr = makeRequest(
    "https://warp.example.com/",
    { headers: { "CF-Connecting-IP": "1.2.3.4", "cf-warp-tag-id": "test-tag" } },
    { ...cfMock, asn: 64500 },
  );
  const dataHdr = (await (await worker.fetch(reqHdr, {}, dummyCtx)).json()) as Record<string, string>;
  assert.equal(dataHdr.warp, "on");

  const headSelf = await worker.fetch(
    makeRequest("https://warp.example.com/", { method: "HEAD", headers: { "CF-Connecting-IP": "104.28.1.1" } }, cfMock),
    {},
    dummyCtx,
  );
  assert.equal(headSelf.status, 200);
  assert.equal(await headSelf.text(), "");
});

test("Invalid IP, private/reserved IP, path traversal, and malformed URI encoding return 400", async () => {
  const badPaths = [
    "/not-an-ip",
    "/1.2.3.4/extra",
    "/bin/..%2Fsecret",
    "/%E0%A4%A",
    "/bin/%ZZ",
    "/127.0.0.1",
    "/10.0.0.1",
    "/169.254.169.254",
    "/192.168.1.1",
    "/::1",
    "/0:0:0:0:0:0:0:1",
    "/0:0:0:0:0:0:0:0",
    "/fe80::1",
    "/fc00::1",
    "/::ffff:192.168.1.1",
    "/::ffff:7f00:1",
    "/::ffff:c0a8:101",
  ];
  for (const p of badPaths) {
    const res = await worker.fetch(makeRequest(`https://warp.example.com${p}`), {}, dummyCtx);
    assert.equal(res.status, 400, `Expected 400 for ${p}`);
  }
});

test("External /<ip> lookup supports fallback chain, WARP detection, and sanitized 502", async () => {
  const origFetch = globalThis.fetch;
  try {
    // Primary geojs returns empty object -> fallback to ip.sb succeeds with WARP IP detection
    globalThis.fetch = (async (input: string | URL | Request) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url.includes("geojs.io")) {
        return new Response(JSON.stringify({}), { status: 200, headers: { "Content-Type": "application/json" } });
      }
      if (url.includes("api.ip.sb")) {
        return new Response(
          JSON.stringify({
            ip: "104.28.10.20",
            country_code: "US",
            city: "San Jose",
            region: "California",
            isp: "Cloudflare",
            asn: 13335,
            latitude: 37.33,
            longitude: -121.89,
            timezone: "America/Los_Angeles",
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      }
      return new Response("unexpected", { status: 500 });
    }) as typeof fetch;

    const okRes = await worker.fetch(makeRequest("https://warp.example.com/104.28.10.20"), {}, dummyCtx);
    assert.equal(okRes.status, 200);
    const okData = (await okRes.json()) as Record<string, string>;
    assert.equal(okData.source, "ip.sb");
    assert.equal(okData.warp, "on");
    assert.equal(okData.asn, "AS13335");

    // All upstreams fail -> 502 without leaking internal details
    globalThis.fetch = (async () => new Response("boom", { status: 503 })) as typeof fetch;
    const failRes = await worker.fetch(makeRequest("https://warp.example.com/1.1.1.1"), {}, dummyCtx);
    assert.equal(failRes.status, 502);
    const failData = (await failRes.json()) as Record<string, unknown>;
    assert.equal(failData.error, "Upstream Lookup Failed");
    assert.equal("details" in failData, false);
  } finally {
    globalThis.fetch = origFetch;
  }
});

test("R2 unified routes serve scripts/binaries with aligned TTL, ETag/304/HEAD/404/502/503", async () => {
  const unconfigured = await worker.fetch(makeRequest("https://warp.example.com/warp.sh"), {}, dummyCtx);
  assert.equal(unconfigured.status, 503);

  const env: Env = {
    ASSETS: createMockR2({
      "scripts/warp.sh": { body: "#!/usr/bin/env bash\necho ok\n", httpEtag: '"etag-warp"' },
      "scripts/api.sh": { body: "#!/usr/bin/env bash\necho api\n", httpEtag: '"etag-api"' },
      "bin/SHA256SUMS": { body: "abc  wireproxy_linux_amd64.tar.gz\n", httpEtag: '"etag-sums"' },
      "bin/wireproxy_linux_amd64.tar.gz": { body: "tarball", httpEtag: '"etag-bin"' },
    }),
  };

  const rScript = await worker.fetch(makeRequest("https://warp.example.com/warp.sh"), env, dummyCtx);
  assert.equal(rScript.status, 200);
  assert.equal(rScript.headers.get("ETag"), '"etag-warp"');
  assert.match(rScript.headers.get("Content-Type") ?? "", /shellscript/);
  assert.equal(await rScript.text(), "#!/usr/bin/env bash\necho ok\n");

  const r304Exact = await worker.fetch(
    makeRequest("https://warp.example.com/warp.sh", { headers: { "If-None-Match": '"etag-warp"' } }),
    env,
    dummyCtx,
  );
  assert.equal(r304Exact.status, 304);

  const r304Weak = await worker.fetch(
    makeRequest("https://warp.example.com/warp.sh", { headers: { "If-None-Match": 'W/"etag-warp"' } }),
    env,
    dummyCtx,
  );
  assert.equal(r304Weak.status, 304);

  const r304List = await worker.fetch(
    makeRequest("https://warp.example.com/warp.sh", { headers: { "If-None-Match": '"other", W/"etag-warp"' } }),
    env,
    dummyCtx,
  );
  assert.equal(r304List.status, 304);

  const rHead = await worker.fetch(
    makeRequest("https://warp.example.com/api.sh", { method: "HEAD" }),
    env,
    dummyCtx,
  );
  assert.equal(rHead.status, 200);
  assert.equal(await rHead.text(), "");

  const rSums = await worker.fetch(makeRequest("https://warp.example.com/bin/SHA256SUMS"), env, dummyCtx);
  assert.equal(rSums.status, 200);
  assert.match(rSums.headers.get("Content-Type") ?? "", /text\/plain/);
  assert.equal(rSums.headers.get("Cache-Control"), "public, max-age=300");

  const rBin = await worker.fetch(
    makeRequest("https://warp.example.com/bin/wireproxy_linux_amd64.tar.gz"),
    env,
    dummyCtx,
  );
  assert.equal(rBin.status, 200);
  assert.equal(rBin.headers.get("Cache-Control"), "public, max-age=300");

  const rMissing = await worker.fetch(makeRequest("https://warp.example.com/bin/missing.tar.gz"), env, dummyCtx);
  assert.equal(rMissing.status, 404);

  const failingEnv: Env = {
    ASSETS: {
      async head() {
        throw new Error("R2 down");
      },
      async get() {
        throw new Error("R2 down");
      },
    } as unknown as R2Bucket,
  };
  const rErr = await worker.fetch(makeRequest("https://warp.example.com/warp.sh"), failingEnv, dummyCtx);
  assert.equal(rErr.status, 502);
});

test("serveR2Asset caches canonical GET key and serves HIT/304/HEAD ignoring query strings", async () => {
  const store = new Map<string, { body: ArrayBuffer; status: number; headers: [string, string][] }>();
  const origCaches = (globalThis as { caches?: unknown }).caches;
  let r2GetCalls = 0;

  const mockCache = {
    async match(key: Request | string) {
      const k = typeof key === "string" ? key : key.url;
      const hit = store.get(k);
      if (!hit) return undefined;
      return new Response(hit.body.slice(0), { status: hit.status, headers: hit.headers });
    },
    async put(key: Request | string, res: Response) {
      const k = typeof key === "string" ? key : key.url;
      const body = await res.arrayBuffer();
      store.set(k, { body, status: res.status, headers: [...res.headers.entries()] });
    },
  };

  Object.defineProperty(globalThis, "caches", {
    value: { default: mockCache },
    configurable: true,
    writable: true,
  });

  const pending: Promise<unknown>[] = [];
  const waitCtx = {
    waitUntil(p: Promise<unknown>) {
      pending.push(p);
    },
    passThroughOnException() {},
  } as unknown as ExecutionContext;

  const env: Env = {
    ASSETS: {
      async head() {
        return null;
      },
      async get(key: string) {
        r2GetCalls++;
        if (key !== "scripts/warp.sh") return null;
        return {
          key,
          version: "1",
          size: 10,
          etag: "etag-c1",
          httpEtag: '"etag-c1"',
          checksums: {},
          uploaded: new Date(),
          storageClass: "Standard",
          writeHttpMetadata() {},
          body: new Response("echo hit!\n").body,
        };
      },
    } as unknown as R2Bucket,
  };

  try {
    const miss = await worker.fetch(makeRequest("https://warp.example.com/warp.sh"), env, waitCtx);
    assert.equal(miss.status, 200);
    assert.equal(await miss.text(), "echo hit!\n");
    await Promise.all(pending);
    assert.equal(r2GetCalls, 1);

    // Query string must canonicalize to the same cache key without hitting R2 again.
    const hit = await worker.fetch(makeRequest("https://warp.example.com/warp.sh?bust=123"), env, waitCtx);
    assert.equal(hit.status, 200);
    assert.equal(await hit.text(), "echo hit!\n");
    assert.equal(r2GetCalls, 1);

    const hit304 = await worker.fetch(
      makeRequest("https://warp.example.com/warp.sh?bust=456", {
        headers: { "If-None-Match": 'W/"etag-c1"' },
      }),
      env,
      waitCtx,
    );
    assert.equal(hit304.status, 304);
    assert.equal(r2GetCalls, 1);

    const hitHead = await worker.fetch(
      makeRequest("https://warp.example.com/warp.sh?bust=789", { method: "HEAD" }),
      env,
      waitCtx,
    );
    assert.equal(hitHead.status, 200);
    assert.equal(await hitHead.text(), "");
    assert.equal(r2GetCalls, 1);
  } finally {
    if (origCaches === undefined) {
      delete (globalThis as { caches?: unknown }).caches;
    } else {
      Object.defineProperty(globalThis, "caches", {
        value: origCaches,
        configurable: true,
        writable: true,
      });
    }
  }
});
