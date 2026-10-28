// Exercises the worker against an in-memory KV: node test.mjs
import assert from "node:assert/strict";
import worker from "./src/index.js";

const store = new Map();
const env = {
  RCL: {
    async get(k, type) {
      const v = store.get(k);
      return v === undefined ? null : type === "json" ? JSON.parse(v) : v;
    },
    async put(k, v) {
      store.set(k, v);
    },
  },
};
const base = "https://r.example/v1/servers/";
const id = "abcdefghijklmnop";
const put = (secret, url) =>
  worker.fetch(new Request(base + id, { method: "PUT", headers: { Authorization: `Bearer ${secret}` }, body: JSON.stringify({ url }) }), env);

assert.equal((await worker.fetch(new Request(base + id), env)).status, 404);
assert.equal((await put("s".repeat(43), "https://a.trycloudflare.com")).status, 200);
let r = await (await worker.fetch(new Request(base + id), env)).json();
assert.equal(r.url, "https://a.trycloudflare.com");
assert.equal((await put("x".repeat(43), "https://evil.example")).status, 403);
assert.equal((await put("s".repeat(43), "https://b.trycloudflare.com")).status, 200);
r = await (await worker.fetch(new Request(base + id), env)).json();
assert.equal(r.url, "https://b.trycloudflare.com");
assert.equal((await put("s".repeat(43), "javascript:alert(1)")).status, 400);
assert.equal((await worker.fetch(new Request(base + "BAD"), env)).status, 400);
console.log("rendezvous worker: all checks passed");
