/**
 * Best-effort push-wake hook for Peel Home when a new incoming Signal message
 * arrives while mobile Peel is backgrounded (plan.md Decided d2).
 *
 * Never includes plaintext message content in the wake payload; mobile Peel
 * wakes up and fetches the event over the authenticated /signal/events route.
 */
export class PushWakeClient {
  constructor({ url, token, timeoutMs = 5000, fetchImpl = globalThis.fetch } = {}) {
    this.url = url || null;
    this.token = token || null;
    this.timeoutMs = timeoutMs;
    this.fetchImpl = fetchImpl;
  }

  get enabled() {
    return Boolean(this.url);
  }

  async wake({ account, chatId, seq, timestamp }) {
    if (!this.url || !this.fetchImpl) return { sent: false, reason: "unconfigured" };
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      const headers = { "content-type": "application/json" };
      if (this.token) headers["authorization"] = `Bearer ${this.token}`;
      const res = await this.fetchImpl(this.url, {
        method: "POST",
        headers,
        body: JSON.stringify({
          type: "signal_wake",
          account: account ?? null,
          chatId,
          seq,
          timestamp,
        }),
        signal: controller.signal,
      });
      return { sent: res.ok, status: res.status };
    } catch (err) {
      return { sent: false, error: err?.message ?? String(err) };
    } finally {
      clearTimeout(timer);
    }
  }
}
