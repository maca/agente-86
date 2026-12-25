import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const shell = await readFile(new URL("../../frontend/static/index.html", import.meta.url), "utf8");

test("the native shell download path has no Blob, object URL, token URL, or Save stage", () => {
  const start = shell.indexOf("function downloadFile(command)");
  const end = shell.indexOf("app.ports.fileRequest.subscribe", start);
  assert.ok(start >= 0 && end > start);
  const download = shell.slice(start, end);
  assert.ok(download.includes("fetch('/api/file/ticket'"));
  assert.ok(download.includes("body: JSON.stringify({ session: command.sessionId, id: command.fileId })"));
  assert.ok(download.includes("url.origin !== window.location.origin"));
  assert.ok(download.includes("anchor.referrerPolicy = 'no-referrer'"));
  for (const forbidden of ["Blob", "createObjectURL", "file.chunks", "anchor.download", "token=", "saveFile", "status: 'saved'"]) {
    assert.equal(download.includes(forbidden), false, forbidden);
  }
  assert.equal(shell.includes("function saveFile(command)"), false);
  assert.equal(shell.includes("command.action === 'save'"), false);
  assert.equal(shell.includes("pdfViewerEnabled: navigator.pdfViewerEnabled === true"), true);
});
