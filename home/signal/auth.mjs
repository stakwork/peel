import { createHmac, timingSafeEqual } from "node:crypto";

const PERSON_PREFIX = "strut-person.";

function sign(kind, payload, secret) {
  return createHmac("sha256", secret).update(`${kind}:${payload}`).digest("base64url");
}

function safeEqual(a, b) {
  const bufA = Buffer.from(a);
  const bufB = Buffer.from(b);
  return bufA.length === bufB.length && timingSafeEqual(bufA, bufB);
}

/**
 * Mints a strut person token (`strut-person.<base64url(claims)>.<hmac>`),
 * matching strut's auth.ts format. Used in tests and local tooling.
 */
export function mintPersonToken(actor, secret, ttlMs = 60 * 86_400_000, now = Date.now()) {
  if (!secret || !actor) throw new Error("actor and secret are required");
  const payload = Buffer.from(JSON.stringify({ actor, exp: now + ttlMs })).toString("base64url");
  return `${PERSON_PREFIX}${payload}.${sign("person", payload, secret)}`;
}

/**
 * Verifies a strut person token signed with `STRUT_API_KEY`.
 * Returns `{ actor, exp }` if valid and unexpired, or `null`.
 */
export function verifyPersonToken(token, secret, now = Date.now()) {
  if (!token || !secret || typeof token !== "string") return null;
  if (!token.startsWith(PERSON_PREFIX)) return null;
  const rest = token.slice(PERSON_PREFIX.length);
  const dot = rest.indexOf(".");
  if (dot <= 0) return null;
  const payload = rest.slice(0, dot);
  const got = rest.slice(dot + 1);
  if (!got) return null;
  const expected = sign("person", payload, secret);
  if (!safeEqual(expected, got)) return null;
  let parsed;
  try {
    parsed = JSON.parse(Buffer.from(payload, "base64url").toString("utf8"));
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object") return null;
  const { actor, exp } = parsed;
  if (typeof actor !== "string" || !actor.length) return null;
  if (typeof exp !== "number" || !(exp > now)) return null;
  return { actor, exp };
}

/**
 * Extracts and verifies a Bearer token from an Authorization header.
 * Accepts either:
 *   1. A Peel Home / BoxLink person token (`strut-person.…`) signed with `strutApiKey`, or
 *   2. A static loopback token (`relayToken`) used by the Mac local SignalSidecar.
 * Returns `{ kind: "person", actor } | { kind: "loopback" }` or `null`.
 */
export function verifyAuthorization(header, { strutApiKey, relayToken, now = Date.now() } = {}) {
  if (typeof header !== "string") return null;
  const match = /^Bearer\s+(\S+)$/i.exec(header.trim());
  if (!match) return null;
  const token = match[1];
  if (relayToken && safeEqual(token, relayToken)) {
    return { kind: "loopback", actor: "local" };
  }
  if (strutApiKey) {
    const claims = verifyPersonToken(token, strutApiKey, now);
    if (claims) return { kind: "person", actor: claims.actor, exp: claims.exp };
  }
  return null;
}
