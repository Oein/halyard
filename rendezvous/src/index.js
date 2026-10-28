// remote-cl rendezvous: remembers each server's current public URL so the
// app can find a server again after its quick tunnel restarts on a new
// address.
//
// Records are not trusted by clients: the app only uses a URL after the
// Noise handshake there proves it reaches the right server. The write
// secret (derived from the server's private key) only keeps others from
// overwriting a record; the first write claims the server id.

const ID = /^[a-z2-7]{16}$/;
const MAX_URL = 512;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const m = url.pathname.match(/^\/v1\/servers\/([^/]+)$/);
    if (!m) {
      return url.pathname === "/" ? text("remote-cl rendezvous\n") : text("not found\n", 404);
    }
    const id = m[1];
    if (!ID.test(id)) return text("bad server id\n", 400);
    const key = `server:${id}`;

    if (request.method === "GET") {
      const rec = await env.RCL.get(key, "json");
      if (!rec) return text("unknown server\n", 404);
      return json({ url: rec.url, updatedAt: rec.updatedAt });
    }

    if (request.method === "PUT") {
      const auth = request.headers.get("Authorization") || "";
      const secret = auth.startsWith("Bearer ") ? auth.slice(7) : "";
      if (secret.length < 32) return text("missing secret\n", 401);
      let body;
      try {
        body = await request.json();
      } catch {
        return text("bad json\n", 400);
      }
      const target = String(body.url || "");
      if (target.length > MAX_URL || !/^https?:\/\/[^\s/]+/.test(target)) {
        return text("bad url\n", 400);
      }
      const hash = await sha256(secret);
      const rec = await env.RCL.get(key, "json");
      if (rec && rec.secretHash !== hash) return text("forbidden\n", 403);
      await env.RCL.put(key, JSON.stringify({ url: target, updatedAt: Math.floor(Date.now() / 1000), secretHash: hash }), {
        // Forget servers that have not checked in for 90 days.
        expirationTtl: 90 * 24 * 3600,
      });
      return json({ ok: true });
    }

    return text("method not allowed\n", 405);
  },
};

async function sha256(s) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function text(body, status = 200) {
  return new Response(body, { status, headers: { "content-type": "text/plain; charset=utf-8" } });
}

function json(v, status = 200) {
  return new Response(JSON.stringify(v), {
    status,
    headers: { "content-type": "application/json", "access-control-allow-origin": "*" },
  });
}
