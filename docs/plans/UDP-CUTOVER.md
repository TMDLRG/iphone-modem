# Cutover runbook: switching to the UDP-capable build

**Status:** ready, not executed. Everything below the "Window" heading interrupts the
connection for a few minutes, so it is done at a chosen time with a fallback connection on.

## What is already done (no interruption)

| Check | Result |
|---|---|
| Bridge compiles (C# 5, `csc.exe` from Windows) | OK, branch `udp-support` |
| Offline bridge harness, `windows/tests/udp_harness.py` (fake phone, loopback only) | 20 / 20 pass |
| App: frame codec unit tests + end-to-end relay test on macOS (CI) | see the branch's *Build iPhone app* run |
| App builds unsigned for iOS (CI) | see the same run; artifact `Modem-unsigned-ipa` |
| New bridge `--self-test --udp` against the **real phone with the current app** | TCP passes; UDP reports "app does not support UDP yet" and changes nothing |
| New bridge `--mode bridge --udp` on a spare port against the real phone | UDP ASSOCIATE refused with `07` (same as today); SOCKS CONNECT and HTTP proxy work |

**Still unverified until the window:** tun2socks talking UDP to the new bridge for real, and
the app's UDP relay on a real iPhone over cellular. Both are checked in step 6 below.

## Compatibility (any order is safe)

| Bridge | App | Result |
|---|---|---|
| old | old | today |
| new, without `--udp` | any | identical to today (unchanged forwarder) |
| new, with `--udp` | old | TCP as today; UDP refused (`07`), logged once |
| old | new | identical to today (the old bridge never sends `0x83`) |
| new, with `--udp` | new, *Allow UDP* on | TCP + UDP |

## Before the window

1. Merge `udp-support` into `main` (or keep running from the branch).
2. Download the IPA from the branch's CI run and keep the current IPA
   (`dist\call-keepalive\Modem-unsigned.ipa`) as the back-out copy.
3. If other devices reach the internet through this PC, tell their users that internet drops
   for about 5 to 10 minutes.
4. The free-Apple-ID signature restarts its 7 days at this install; good time to renew anyway.

## Window (about 15 minutes)

1. **Turn Personal Hotspot on** and connect the PC to it (Wi-Fi). This is the fallback.
2. **Close the Modem Bridge window** (Ctrl+C). Windows falls back to the hotspot. Check with
   `windows\ModemBridge.exe --where`.
3. **Install the new IPA** with Sideloadly. Close Sideloadly completely (tray helper too).
   Open Modem: *Tethering on*, *Allow UDP* on, *UDP sessions 0*.
4. **Swap the bridge exe:** in `windows\`, rename `ModemBridge.exe` to `ModemBridge.prev.exe`
   (possible now that it is stopped; delete `ModemBridge.old.exe` too), then run
   `powershell -ExecutionPolicy Bypass -File windows\setup.ps1` to build the new one.
5. **Self-test:** `windows\ModemBridge.exe --self-test --udp` must print *Self-test passed* and
   *UDP check passed*.
6. **Start `Start Modem (with UDP).cmd`.** Expect the green SAFE banner and *UDP check passed*.
   Then verify:
   - `nslookup example.com 1.1.1.1` answers (plain UDP DNS through the phone);
   - the status line shows `UDP sessions` above 0 and UDP bytes moving;
   - a QUIC site such as `https://cloudflare-quic.com` reports HTTP/3;
   - a short test video call connects without a TURN/TCP fallback warning;
   - `Prove Modem.cmd` still shows traffic only on the Modem adapter;
   - from a LAN device behind the PC (if any): a UDP DNS query to 1.1.1.1 is answered.
7. **Turn Personal Hotspot off.** Run `--where` once more.

## Back-out (any time)

- **Quickest:** close the window and start `Start Modem.cmd` (no `--udp`). The new bridge then
  behaves exactly like the old one.
- **Bridge:** delete `windows\ModemBridge.exe` and rename `ModemBridge.prev.exe` back.
- **App:** switch *Allow UDP* off (the bridge then reports UDP off), or reinstall the back-out IPA.
- **Code:** `main` before the merge is commit `87ca868`.

## After the window (first days)

- Watch the status line: UDP sessions, UDP bytes, and the overall sent/received balance
  (uplink contention, plan risk R9).
- Compare video-call freezes with the days before. The phone-path stalls are a separate
  issue and are not fixed by UDP.
