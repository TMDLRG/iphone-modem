# Build plan: UDP support behind a switch

**Status:** planned, not started. Written 2026-12-15. Nothing in this file is implemented yet.
**Owner of the decision:** the repository owner. Build only when asked.

## Why

Modem carries TCP only. That breaks or degrades:

- video calls (WebRTC, Teams, Zoom, Meet) that fall back to TCP/TLS relays and freeze for
  seconds on any hiccup;
- HTTP/3 (QUIC) in browsers and YouTube (falls back to TCP, works but slower to recover);
- plain UDP DNS from LAN devices behind this PC (see "Related incident" below);
- games, WireGuard, Tailscale direct paths.

The USB link (Apple usbmux) only carries byte streams, but UDP datagrams can be **framed inside
a stream**. The USB hop is local and lossless, so the usual "UDP over TCP" head-of-line penalty
is small there; cellular loss still behaves like normal UDP because the phone sends real UDP.

## What it will NOT fix (set expectations)

- Stalls of the phone path: Apple Mobile Device Service refusing new usbmux connects
  (`Can't reach Apple Mobile Device Service at 127.0.0.1:27015`) and brief cellular loss
  (`SOCKS error 3`). UDP rides the same link.
- Uplink contention. In the test lab the bridge counted about twice as much sent as received;
  UDP may add to that.
- iOS suspending the app. If the app stops, UDP stops too.

## Design

```
 Windows app ─UDP─► Wintun ─► tun2socks ──SOCKS5 UDP ASSOCIATE (TCP 127.0.0.1:1080)──► ModemBridge
                                   │                                                     │
                                   └──UDP datagrams (SOCKS5 UDP header) ─► 127.0.0.1:<relay port>
                                                                                         │
                     one usbmux stream per ASSOCIATE, length-framed datagrams ◄──────────┘
                                                                                         ▼
                     Modem app: NWConnection(.udp), requiredInterfaceType = .cellular ─► Internet
```

### Wire protocol, PC ↔ phone (new, private)

On a fresh usbmux stream to the app's proxy port, the bridge sends a normal SOCKS5 greeting
(`05 01 00`) and then a request with a **private command `0x83` ("UDP over stream")** and the
address `0.0.0.0:0`. The app replies `05 00 00 01 0 0 0 0 0 0` and switches the stream to framed
mode. An old app replies `05 07 ...` (command not supported): the bridge then logs once
"The Modem app on the phone is too old for UDP; UDP stays off" and keeps working TCP-only.

Framed mode, both directions, repeated:

```
 u16 big-endian  frame length (bytes after this field)
 u8              address type: 1 = IPv4, 4 = IPv6, 3 = domain (u8 length + name)
 address bytes
 u16 big-endian  port
 payload         the UDP datagram
```

PC→phone: destination of the datagram. Phone→PC: source of the reply. Max payload 65,507;
frames above 1,500 bytes of payload are allowed but expect fragmentation on cellular.

### Windows bridge (`windows/ModemBridge.cs`, C# 5, csc.exe)

1. **Option.** Add `--udp` (off by default) in `Options` (around line 33) and the argument switch
   (around line 352, next to `--dns`). Document in `--help`. Add `--udp-idle <seconds>`
   (default 60).
2. **Intercept ASSOCIATE.** `Forwarder.Handle` (around line 1036) is a blind pipe today. When
   `--udp` is on, read the SOCKS5 greeting and request from the client first:
   - command `0x01` (CONNECT): replay the bytes already read to the phone stream, then
     `Net.Relay` as now (no behaviour change);
   - command `0x03` (UDP ASSOCIATE): handle locally (step 3);
   - when `--udp` is off, keep the blind pipe exactly as now (the phone answers `0x07`).
3. **UDP relay per ASSOCIATE.** Bind a `UdpClient` on `127.0.0.1:0`, reply to tun2socks with its
   port (`05 00 00 01 7F 00 00 01 <port>`), open one usbmux stream to the phone and do the `0x83`
   handshake. Then:
   - datagram from tun2socks: strip the SOCKS5 UDP header (`RSV RSV FRAG ATYP ADDR PORT`), drop
     fragments (`FRAG != 0`), frame it, write to the stream;
   - frame from the phone: add the SOCKS5 UDP header, send to the tun2socks source endpoint;
   - tear everything down when the control TCP connection from tun2socks closes, the stream
     closes, or nothing moves for `--udp-idle` seconds;
   - only accept datagrams from 127.0.0.1 and from the endpoint that sent the first datagram.
   Reuse `SIO_UDP_CONNRESET` handling from `DnsForwarder` (around line 1128).
4. **tun2socks.** `Tunnel.Start` (around line 1277) already points tun2socks at the local SOCKS5
   proxy; tun2socks v2.7.0 uses UDP ASSOCIATE for UDP automatically. Add `--udp-timeout` matching
   `--udp-idle`. Confirm the exact flag name with `tun2socks.exe --help` (pinned v2.7.0).
5. **DNS.** Keep the TCP DNS forwarder as the default. Optionally later: with `--udp`, allow the
   LAN forwarder path to use UDP. Not part of the first cut.
6. **Counters.** Add UDP datagrams/bytes up and down to the 10-second status line.
7. **Safety check.** With `--udp`, extend the start-up self-test: one DNS query sent as **UDP**
   through the `0x83` path to `1.1.1.1:53`. If it fails, log it and continue TCP-only (do not
   abort full mode).

### iPhone app (`ios/Modem/`, Swift 5, iOS 15)

1. **Accept `0x83`.** In `ProxySession.swift` the request handler rejects anything but CONNECT
   (`guard command == 0x01`, around line 158). Add `0x83` → hand the connection to a new
   `UdpRelaySession` (new file `UdpRelay.swift`) and reply success.
2. **`UdpRelaySession`.** Reads frames from the client connection; for each destination keeps an
   `NWConnection` with `NWParameters.udp`, `requiredInterfaceType = .cellular`, Wi-Fi/wired/
   loopback prohibited (same as TCP in `attempt(...)`, around line 380). Map destination →
   connection; receive loop on each writes reply frames back. Idle-close each flow after 60 s;
   cap flows per session (for example 256) and total (for example 2,048).
3. **NAT64.** IPv4 literals on the IPv6-only carrier: reuse `Nat64.shared` (`synthesize`,
   `preferSynthesis`) exactly as `connectUpstream` does (around line 344).
4. **Switch in the app.** Add a toggle "Allow UDP (needs a PC bridge started with --udp)",
   default on, stored like the other options in `TetherController.swift`. When off, answer `0x07`.
5. **Stats.** Count UDP bytes into `ProxyStats`; show "UDP flows" in the Traffic section.
6. **Loopback-only rule stays.** UDP relay streams arrive over the same loopback listener.

### Launchers and docs

- `Start Modem.cmd`: keep as is. Add `Start Modem (with UDP).cmd` passing `--udp`, so the switch
  is opt-in and easy to back out (close the window, use the normal launcher).
- Update README (Limitations: "TCP only" → "TCP; UDP optional with --udp"), INSTALL (new
  launcher), docs/ARCHITECTURE.md (protocol section above), docs/TROUBLESHOOTING.md (new
  messages), and remove the "UDP cannot cross the USB link" wording where it is now wrong
  (DnsForwarder comment around line 1100, README, ARCHITECTURE "Not built").

## Test plan

1. **Offline harness** (no phone): extend the fake usbmuxd + fake phone used during development
   (Python; recreate if the old scratch copies are gone) to speak `0x83` framing and echo
   datagrams. Test: framing round trip, domain/IPv4/IPv6 address types, 64 KB payload, idle
   timeout, old-app `0x07` fallback, tun2socks ASSOCIATE handshake.
2. **Real phone, without touching the live connection:** run a second bridge with
   `--mode bridge --udp --port 1081 --dns-port 5353` (no routes changed) and test with a small
   SOCKS5-UDP client: DNS to 1.1.1.1:53, NTP to time.cloudflare.com:123, a QUIC page via
   `curl --http3` through the SOCKS proxy if available.
3. **Full mode with UDP** only with a fallback connection available (Personal Hotspot on):
   `nslookup` (UDP), a WebRTC test call, `https://cloudflare-quic.com` showing HTTP/3, and
   `windows\prove-modem.ps1` to confirm bytes still leave only through Modem.
4. **Soak:** an hour of video call plus browsing; compare freezes with and without `--udp`.

## Rollout (the PC's only internet is Modem)

1. Turn Personal Hotspot on (the app reinstall and bridge restart interrupt the link).
2. Build the IPA via the *Build iPhone app* workflow; install with Sideloadly; open Modem.
3. Rebuild the bridge (`windows/setup.ps1`; rename the running exe aside first).
4. Start with `Start Modem (with UDP).cmd`; check the SAFE banner and the UDP self-test line.
5. Back out at any time: close the bridge window and start `Start Modem.cmd` (TCP-only).

## Related incident (context for whoever picks this up)

2026-12-15, test lab: devices on a LAN that reaches the internet through the Modem PC lost
internet for about 32 minutes. A gateway on that LAN fell back to plain UDP DNS when its
TCP-based DNS forwarder stopped answering, and Modem drops UDP. The forwarder went quiet while
the phone path stalled (bridge log: usbmux connect refused, SOCKS error 3). UDP support would
make that fallback work, but the stalls themselves are a separate problem still being
investigated.

## Where things are

| What | Where |
|---|---|
| Bridge | `windows/ModemBridge.cs` (`Options`, `Forwarder`, `Socks`, `DnsForwarder`, `Tunnel`) |
| App proxy | `ios/Modem/ProxySession.swift`, `ProxyServer.swift`, `Nat64.swift` |
| App settings | `ios/Modem/TetherController.swift`, `ContentView.swift` |
| Build | `.github/workflows/build-ios.yml`, `windows/setup.ps1` |
| Docs to update | `README.md`, `INSTALL.md`, `docs/ARCHITECTURE.md`, `docs/TROUBLESHOOTING.md` |
