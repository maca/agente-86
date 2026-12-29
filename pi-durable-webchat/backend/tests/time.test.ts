import assert from "node:assert/strict";
import test from "node:test";
import { formatLocalNow } from "../src/worker/time.ts";

test("local now includes date, time, timezone and UTC offset", () => {
  const date = new Date("2026-12-28T10:27:00Z");
  assert.equal(
    formatLocalNow(date, "America/Mexico_City"),
    "2026-12-28 04:27 (America/Mexico_City, UTC-06:00)",
  );
  assert.equal(
    formatLocalNow(date, "Europe/Berlin"),
    "2026-12-28 11:27 (Europe/Berlin, UTC+01:00)",
  );
});

test("local now handles midnight and UTC without a 24-hour clock", () => {
  assert.equal(
    formatLocalNow(new Date("2026-01-01T00:00:00Z"), "UTC"),
    "2026-01-01 00:00 (UTC, UTC+00:00)",
  );
});
