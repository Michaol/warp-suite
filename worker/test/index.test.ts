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

test("OPTIONS returns 204 CORS and POST returns 405", async () => {
  const opt = await worker.fetch(makeRequest("https://warp.example.com/", { method: "OPTIONS" }), {}, dummyCtx);
  assert.equal(opt.status, 204);
  assert.equal(opt.headers.get("Access-Control-Allow-Origin"), "*");

  const post = await worker.fetch(makeRequest("https://warp.example.com/", { method: "POST" }), {}, dummyCtx);
  assert.equal(post.status, 405);
});

test("GET/HEAD / reads native request.cf and detects WARP + localization", async () => {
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

  const headSelf = await worker.fetch(
    makeRequest("https://warp.example.com/", { method: "HEAD", headers: { "CF-Connecting-IP": "104.28.1.1" } }, cfMock),
    {},
    dummyCtx,
  );
  assert.equal(headSelf.status, 200);
  assert.equal(await headSelf.text(), "");
});

test("Invalid IP, path traversal, and malformed URI encoding return 400", async () => {
  const bad1 = await worker.fetch(makeRequest("https://warp.example.com/not-an-ip"), {}, dummyCtx);
  assert.equal(bad1.status, 400);

  const bad2 = await worker.fetch(makeRequest("https://warp.example.com/1.2.3.4/extra"), {}, dummyCtx);
  assert.equal(bad2.status, 400);

  const bad3 = await worker.fetch(makeRequest("https://warp.example.com/bin/..%2Fsecret"), {}, dummyCtx);
  assert.equal(bad3.status, 400);

  const bad4 = await worker.fetch(makeRequest("https://warp.example.com/%E0%A4%A"), {}, dummyCtx);
  assert.equal(bad4.status, 400);

  const bad5 = await worker.fetch(makeRequest("https://warp.example.com/bin/%ZZ"), {}, dummyCtx);
  assert.equal(bad5.status, 400);
});

test("R2 unified routes serve scripts and binaries with strong/weak ETag/304/HEAD/404/503", async () => {
  const unconfigured = await worker.fetch(makeRequest("https://warp.example.com/warp.sh"), {}, dummyCtx);
  assert.equal(unconfigured.status, 503);

  const env: Env = {
    ASSETS: createMockR2({
      "scripts/warp.sh": { body: "#!/usr/bin/env bash\necho ok\n", httpEtag: '"etag-warp"' },
      "scripts/api.sh": { body: "#!/usr/bin/env bash\necho api\n", httpEtag: '"etag-api"' },
      "bin/SHA256SUMS": { body: "abc  wireproxy_linux_amd64.tar.gz\n", httpEtag: '"etag-sums"' },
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

  const rMissing = await worker.fetch(makeRequest("https://warp.example.com/bin/missing.tar.gz"), env, dummyCtx);
  assert.equal(rMissing.status, 404);
});
