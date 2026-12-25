import test from "node:test";
import assert from "node:assert/strict";
import { DOWNLOAD_TICKET_TTL_MS, DownloadTickets, MAX_DOWNLOAD_ID_CHARS, validDownloadId } from "../src/download-tickets.ts";

function parts(url: string): { ticket: string; session: string; id: string } {
  const parsed = new URL(url, "http://localhost");
  return {
    ticket: parsed.searchParams.get("ticket") ?? "",
    session: parsed.searchParams.get("session") ?? "",
    id: parsed.searchParams.get("id") ?? "",
  };
}

test("download tickets are opaque, short lived, bound, and single use", () => {
  let now = 1000;
  const tickets = new DownloadTickets({ now: () => now });
  const issued = tickets.issue("login-secret", "session/one", "call:one");
  assert.ok(issued);
  assert.equal(issued.expiresAt, 1000 + DOWNLOAD_TICKET_TTL_MS);
  const { ticket, session, id } = parts(issued.url);
  assert.match(ticket, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(issued.url.includes("login-secret"), false);
  assert.equal(session, "session/one");
  assert.equal(id, "call:one");
  assert.deepEqual(tickets.consume(ticket, session, id, (token) => token === "login-secret"), {
    loginToken: "login-secret", sessionId: session, fileId: id,
  });
  assert.equal(tickets.consume(ticket, session, id, () => true), undefined);
  assert.equal(tickets.size, 0);
});

test("wrong bindings and dead logins consume without revealing which check failed", () => {
  const tickets = new DownloadTickets();
  for (const [session, file, live] of [["other", "call-1", true], ["s", "other", true], ["s", "call-1", false]]) {
    const issued = tickets.issue("login", "s", "call-1")!;
    const { ticket } = parts(issued.url);
    assert.equal(tickets.consume(ticket, session, file, () => live), undefined);
    assert.equal(tickets.consume(ticket, "s", "call-1", () => true), undefined);
  }
});

test("expiry, malformed values, and cleanup are strict", () => {
  let now = 0;
  const tickets = new DownloadTickets({ ttlMs: 60, now: () => now });
  const first = tickets.issue(undefined, "s", "one")!;
  now = 60;
  assert.equal(tickets.consume(parts(first.url).ticket, "s", "one", () => true), undefined);
  const second = tickets.issue(undefined, "s", "two")!;
  const ticket = parts(second.url).ticket;
  for (const malformed of [undefined, "", "x", ticket + "x", ticket.slice(1), 42]) {
    assert.equal(tickets.consume(malformed, "s", "two", () => true), undefined);
  }
  assert.equal(tickets.size, 1);
  assert.equal(tickets.consume(ticket, "s", "two", () => true)?.fileId, "two");
  const third = tickets.issue(undefined, "s", "three")!;
  now = 120;
  tickets.prune();
  assert.equal(tickets.size, 0);
  assert.equal(tickets.consume(parts(third.url).ticket, "s", "three", () => true), undefined);
  assert.equal(validDownloadId("x".repeat(MAX_DOWNLOAD_ID_CHARS)), true);
  assert.equal(validDownloadId("x".repeat(MAX_DOWNLOAD_ID_CHARS + 1)), false);
  assert.equal(validDownloadId(""), false);
  assert.equal(validDownloadId(1), false);
});

test("global and per-login cardinality limits recover after consumption or logout", () => {
  const tickets = new DownloadTickets({ maxTickets: 3, maxTicketsPerLogin: 2 });
  const one = tickets.issue("one", "s", "1")!;
  tickets.issue("one", "s", "2");
  assert.equal(tickets.issue("one", "s", "3"), undefined);
  const other = tickets.issue("two", "s", "4")!;
  assert.equal(tickets.issue("three", "s", "5"), undefined);
  tickets.closeStale((token) => token === "one");
  assert.equal(tickets.size, 1);
  assert.ok(tickets.issue("one", "s", "6"));
  const current = parts(other.url);
  assert.ok(tickets.consume(current.ticket, current.session, current.id, () => true));
  assert.equal(tickets.size, 1);
  tickets.close();
  assert.equal(tickets.size, 0);
});
