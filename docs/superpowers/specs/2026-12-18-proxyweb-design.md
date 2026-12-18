# ProxyWeb Design

**Status:** Approved for specification review  
**Date:** 2026-12-18

## Purpose and scope

ProxyWeb is OmniDesk's isolated web browser and download workspace for reaching an already-running SOCKS5, HTTP, or HTTPS proxy inside the user's Tailnet. A profile targets a Tailnet IP address or MagicDNS hostname, such as `100.x.y.z:1080`. The workspace sends browser traffic and browser downloads through that proxy without changing iOS system proxy settings or the behavior of LinkDesk and NodePilot.

The implementation reuses the application's one embedded `tsnet` node and Go Bridge. It does not start a second Tailscale node and does not expose a proxy server to other devices.

## User experience

ProxyWeb has three tabs:

1. **Browser**: address/search entry, forward/back/reload controls, desktop mode, private browsing, and tab switching. A small status line identifies the selected profile and whether the local relay is usable.
2. **Proxy profiles**: create, edit, test, select, or remove named SOCKS5, HTTP, and HTTPS proxy profiles. The editor validates the server, port, and optional credentials before saving. Passwords are never displayed after being saved.
3. **Downloads**: the browser's downloads, their state, filename, and file actions (preview, share, delete). Files live in OmniDesk's app-owned Downloads directory.

On selection, ProxyWeb configures the relay, waits for it to report listening, and only then rebuilds browser tabs with the resulting proxy settings. If the relay fails, existing tabs remain visible and navigation is blocked with a clear, actionable status.

## Architecture and data flow

```text
Profile + Keychain password
          |
          v
Swift ProxyWebStore -- authenticated loopback request --> Go Bridge
                                                        |
                                                        v
                         tsnet dialer --> Tailnet upstream proxy
                                                        |
                                                        v
                                  local 127.0.0.1 relay port
                                                        |
                                                        v
       iOS 17+ WKWebView proxy configuration ---> browser and WKDownload
```

### Swift layer

- `ProxyProfile` stores non-secret fields in `UserDefaults`: UUID, display name, protocol, upstream host and port, and TLS policy. Credentials are held in the existing Keychain wrapper under a profile-specific key.
- `ProxyWebStore` owns profile persistence and exposes configuration, refresh, and test operations. It validates inputs locally before calling the bridge and maps bridge failures to user-facing errors without including a password.
- `ProxyWebBrowserModel` owns all `WKWebView` instances. Browser instances are recreated only after a new relay is ready because WebKit proxy configuration is immutable once a web view has been made. The model preserves each tab URL and desktop-mode preference during the controlled rebuild.
- `ProxyDownloadManager` receives `WKDownload` callbacks, chooses a safe unique destination in the Downloads directory, publishes progress/state, and exposes preview/share/delete actions.

### Go Bridge and tsnet layer

- `POST /_bridge/proxyweb/configure` validates the requested protocol and upstream address, then starts/replaces an authenticated in-process relay on a loopback-only ephemeral port.
- The relay dials the upstream proxy through the already-running `tsnet` server for Tailnet transport. It supports SOCKS5 CONNECT and HTTP/HTTPS proxy forwarding, including optional basic or SOCKS username/password authentication.
- `GET /_bridge/proxyweb/state` reports only safe state: listening, local port, selected mode/transport, upstream address, and sanitized latest error.
- `POST /_bridge/proxyweb/test` makes bounded test connections via the pending profile, returning reachability, latency, route, and non-secret per-site results. It must not persist an unselected test configuration.

All bridge requests use the existing loopback token. The bridge never binds the relay to a LAN or Tailnet interface.

## Browser compatibility

Full proxied browsing relies on iOS 17 or later WebKit proxy configuration. On iOS 16, ProxyWeb allows profile management and relay testing but displays a persistent, explicit compatibility message for proxied browser navigation. It does not silently fall back to a direct browser path for a selected proxy profile. The direct built-in profile may still browse normally.

Direct browsing is an explicit profile, not a failure fallback. It uses no upstream proxy. `auto` and `tailscale` transport choices are retained only where their distinction is meaningful to the Go relay; a Tailnet upstream profile uses the tsnet route.

## Failure handling

- Invalid or incomplete profile: disable activation and show the specific field to correct.
- Tailscale offline or still connecting: keep the profile selected but show a retryable waiting state; do not replace a working active browser relay until the replacement is ready.
- DNS, refused connection, authentication, TLS, and unsupported protocol failures: report a concise classified message and retain diagnostic detail in protected application logs without credentials.
- Relay loss after backgrounding: on return, recover the existing Go Bridge, refresh relay state, and rebuild browser views only if the relay port changed.
- Download failure or cancellation: keep the record with a retryable failed state; remove partial files before marking it failed.

## Security and privacy

- Passwords are stored only in Keychain and passed to the bridge only for the immediate configure/test request.
- Passwords, `Proxy-Authorization` headers, and full authenticated URLs are redacted from app and Go logs.
- TLS validation remains enabled by default. Disabling validation is an explicitly labelled per-profile escape hatch for self-signed proxy servers.
- Private mode uses a non-persistent WebKit website data store. It does not retroactively erase files downloaded by the user.

## Test strategy

1. Swift unit tests cover profile validation, persistence serialization, Keychain key selection, redaction, and browser rebuild decisions.
2. Go unit tests cover profile validation, loopback-only listener binding, SOCKS5 and HTTP CONNECT forwarding, upstream authentication, test timeouts, and error redaction.
3. Bridge endpoint tests cover configure/state/test response decoding and confirm that a failed replacement leaves the existing relay untouched.
4. Manual device verification covers a Tailnet SOCKS5 proxy and an HTTP proxy: open HTTPS pages, authenticate when required, download a file, open/share it, switch profiles, background/foreground the app, and confirm NodePilot and LinkDesk remain unchanged.

## Out of scope

- System-wide iOS proxy configuration.
- Exposing the device as a proxy server.
- PAC files, proxy auto-discovery, traffic interception, or bypass-rule engines.
- Automatic discovery of arbitrary proxy services on Tailnet devices. Users provide the host and port.

