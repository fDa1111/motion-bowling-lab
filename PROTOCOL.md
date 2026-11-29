# Motion Bowling Lab — wire protocol v1 (FIXED)

**The iPhone controller implementation in this repository is the source of truth for the client message format.** Do not unilaterally change field names in the PC/TV implementation. All messages are JSON text over WebSocket, with `v:1`.

## Connections

- iPhone: GitHub Pages over `https://`, then WebSocket over **`wss://…trycloudflare.com/ws`** to PC's Node.js process via Cloudflare Quick Tunnel.
- TV: `http://<PC-LAN-IP>:8787/tv` via LAN; TV may use same-host `ws://<PC-LAN-IP>:8787/ws` as ordinary HTTP origin.
- Cloudflare tunnel example: `cloudflared tunnel --url http://localhost:8787`.
- TV QR must link to the controller's public Pages URL, e.g.
  `https://USER.github.io/motion-bowling-lab/?server=wss%3A%2F%2FEXAMPLE.trycloudflare.com%2Fws&room=BOWL7K2&token=<secure_random_join_token>`.
- `room` length 3–32, uppercase A–Z, digits, `_`, `-`; `token` is a 12–128 character, cryptographically random base64url/hex opaque join secret. **Never use the room code alone as authorization.**
- Browser controller prompts for name and connection. TV displays QR and player count. 1–4 controllers supported.

## Controller → PC

First message on socket (must be acknowledged):

```json
{"v":1,"type":"join","room":"BOWL7K2","token":"BASE64URL_SECRET","name":"Игрок","client":"pwa","capabilities":{"motion":false}}
```

After successful `welcome`, it may send:

```json
{"v":1,"type":"capabilities","motion":true}
{"v":1,"type":"grab","seq":1,"t":1796000000000}
{"v":1,"type":"motion","seq":2,"t":1796000000040,"aim":0.3,"accel":7.1,"gyro":120,"holding":true}
{"v":1,"type":"throw","seq":3,"t":1796000000230,"power":0.72,"aim":0.3,"spin":-0.18,"features":{"rawPeakAcceleration":12.4,"weightedPeakAcceleration":10.2,"weightedMeanAcceleration":6.4,"sampleCount":22},"simulated":false}
{"v":1,"type":"cancel","seq":4,"t":1796000000270}
{"v":1,"type":"ping","t":1796000000300}
```

`power` ∈ [0,1] (arcade estimate, **not** real m/s); `aim` ∈ [-1,1] (left/right), `spin` ∈ [-1,1]. Sensor-derived `motion` is sent up to 20 Hz while holding. The PC must clamp, validate, and rate-limit all client parameters; no client code is trusted as authoritative. `seq` increases monotonically per client session.

## PC → controller

```json
{"v":1,"type":"welcome","room":"BOWL7K2","playerId":"p1","playerNumber":1,"yourTurn":true,"players":[{"id":"p1","name":"Игрок"}],"phase":"ready"}
{"v":1,"type":"state","room":"BOWL7K2","activePlayerId":"p1","yourTurn":true,"phase":"ready","players":[{"id":"p1","name":"Игрок"}]}
{"v":1,"type":"throw-result","playerId":"p1","pins":7,"power":0.72,"aim":0.3,"spin":-0.18}
{"v":1,"type":"pong","t":1796000000300}
{"v":1,"type":"error","message":"Неверный ключ комнаты"}
```

The controller only enables the hold/throw buttons if `yourTurn:true` or `activePlayerId` matches its `playerId`. PC must send updated `state` messages after turn changes. On failed `join`, send `error` then close. `throw-result` may be omitted in earliest smoke tests, but recommended.

## TV protocol

PC/DeepSeek may design TV-facing protocol independently, but DO NOT alter the phone protocol. Suggested: TV connects to `/ws`, sends `{"v":1,"type":"host-join","room":"BOWL7K2","hostToken":"..."}`, then receives roster/motion/grab/throw and renders 2D ball and pins. Protect the TV/host role so an arbitrary client cannot seize a room.

## Required test phases

1. Without PC: open GitHub Pages on iPhone, click **«Проверить контроллер без телевизора»**, **«Разрешить датчики движения»**, calibrate, swing while holding button, release; see calculated power/aim/spin. Simulated throw also works.
2. With PC and tunnel: phone scans TV QR, joins, simulated throw reaches TV. If this fails, debug WebSocket and tunnel before sensors.
3. Real throw: use phone motion; TV responds to release; direction changes when tilted; strength responds to swing.
4. At least two phones: separate names, roster, turn switching, independent calibration; no cross-room events.
5. Network disconnect: status is visible and reconnect is possible.

## Known limitations

- Physical hand velocity and spatial position cannot be reconstructed accurately over long intervals by integrating consumer phone acceleration; the throw estimator is an arcade heuristic.
- On iOS, motion permission must be explicitly requested from a user gesture and the page must be HTTPS.
- `ws://192.168.x.x` from HTTPS GitHub Pages is not a reliable cross-browser choice; use the secure WSS tunnel.
- Quick Tunnel's domain changes when restarted, so create a fresh QR for each new tunnel.
- Do not install or modify TV firmware, OEM launcher, system bridges, or use SSH: only TV browser and existing WebShell if diagnostics are needed.