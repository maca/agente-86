# Visible daily Chromium

An alternative browser path for tasks that need the daily profile's existing
login state. It is deliberately independent of `chrome-ctl`, `agent-browser`,
the DevTools MCP server, and every headless profile and socket.

## Components

- `visible-browser.nix` pins Sallyport 0.27.0, MCP 1.26.0, and the matching MV3
  extension. No upstream extension or automation code is maintained here.
- `home/programs/chromium.nix` loads the extension only in the daily profile.
- The gate owns one Sallyport stdio client per leased directory scope. Its
  secret and broker socket live under `~/.pass-sandbox/gate/browser/`, already
  sealed from every sandbox.
- `browser-ctl`, installed beside the other gate clients, registers each call
  through `pass-sandbox-exec` and sends it over the scope's existing gate
  socket. No Sallyport credential or control socket is visible to the agent.

Sallyport's broker supplies per-client tab ownership, agent-owned windows,
authenticated clients, and a global domain allowlist. The gate additionally
requires broker mode: Sallyport's standalone fallback is refused because it
lacks that isolation. `evaluate`, `fetch_in_page`, uploads, and host-file write
tools are refused even if enabled in the extension.

The domain allowlist is global to Sallyport, not per pass-sandbox scope. A lease
controls **when and which directory** may drive the browser; the extension's
allowlist controls **which sites** every leased client may drive.

## One-time setup

Activate the home configuration and restart daily Chromium to pick up its new
launcher. Alternatively, load the extension manually without restarting:

```sh
pass-sandbox browser setup
```

Follow the printed steps in the daily profile: load the unpacked path, paste
the pairing secret into Sallyport, and add only the necessary domains. The
secret is local and no Claude/Kimi account is needed. Do not enable JavaScript
evaluation for normal use.

## Per-session use

On the host, in the project directory:

```sh
pass-sandbox browser unlock -t 900
pass-sandbox browser status
```

Inside the sandbox:

```sh
browser-ctl navigate https://example.com
browser-ctl --tab TAB_ID snapshot '{"compact":true}'
browser-ctl --tab TAB_ID click @e3
browser-ctl --tab TAB_ID fill @e4 "text"
browser-ctl --tab TAB_ID --output /tmp/page.png screenshot
browser-ctl --tab TAB_ID close_tab
```

`navigate` returns the new owned `tabId`; use it for every later operation.
`browser-ctl tools` lists the filtered catalogue. `browser-ctl status` checks
extension connectivity without touching a tab.

Revoke on the host:

```sh
pass-sandbox browser lock
```

Expiry, lock, and scope cleanup terminate only that scope's client. Other
scopes keep their clients. The shared Sallyport broker can remain running idle;
a disconnected client cannot drive anything, and its owned tabs are released
according to Sallyport's lifecycle rules.

## Verification

```sh
nix build .#sallyport .#sallyport-extension .#pass-sandbox-gate .#pass-sandbox
nix build .#checks.aarch64-darwin.visible-browser-gate
```

The gate check uses synthetic state and a nonstandard loopback port. It covers
real broker startup, MCP initialization, required broker mode, tool filtering,
lease refusal, immediate lock, and TTL expiry. It does not launch a browser.
The Sallyport package build also runs upstream's daemon tests, extension
TypeScript typecheck, and extension unit tests.

Final acceptance needs the manual extension setup above, then a navigation to
an allowlisted test origin, a compact snapshot, interaction, screenshot, lock,
and verification that the tab is no longer controllable. Exercise this on the
macOS host: the VM cannot test the visible Chromium extension or Seatbelt.
