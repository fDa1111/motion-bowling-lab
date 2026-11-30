# Motion Bowling Lab — iPhone controller for a TV browser experiment

A dependency-free static web controller, ready for GitHub Pages. It reads `DeviceMotionEvent` and `DeviceOrientationEvent`, lets a user hold/release a virtual bowling ball, calculates arcade strength/direction/spin, and sends JSON over WSS to a PC game server. 4-player pairing and turn-taking depend on the PC server.

**No App Store, certificates, TestFlight or native app.** Use Safari on iPhone. The TV game and game server are separate; see `PROTOCOL.md` and `DEEPSEEK_TASK.md`.

## Publish

1. Create **public** repository named `motion-bowling-lab`.
2. Put ALL repository files (including `index.html`, `controller.mjs`, `motion-core.mjs`, CSS, icons, manifest) in the repository root, push to `main`.
3. GitHub → Settings → Pages → **Deploy from a branch** → `main` → `/(root)` → Save.
4. Open `https://YOUR_GITHUB_USERNAME.github.io/motion-bowling-lab/` on iPhone Safari.
5. Click **«Проверить контроллер без телевизора»** and enable motion sensors. Calibrate in your default phone position. Hold the large virtual ball, move the phone carefully, release. Expect power, aim and spin values.
6. For PC pairing, follow `PROTOCOL.md`. Scanning the TV QR prefills WSS URL, room code, and a temporary join token.

## Test without a TV

- Safari must be allowed to use motion/orientation sensors. If the OS refuses or the events are not dispatched, the page will say so.
- An on-screen button **«Проверочный бросок без движения»** bypasses sensor calculations to test networking.
- **Do not physically throw the phone.** In arcade games, a comfortable short forward swing is sufficient.

## Local checks

```sh
node --check controller.mjs
node --test tests/motion-core.test.mjs
```

## Design choices

- No frameworks, trackers, remote fonts or CDNs: light enough for mobile Safari.
- Pure estimator in `motion-core.mjs` is unit-tested.
- Local demo needs no server. Live mode requires WSS (`ws://` allowed only for localhost development).
- Sensor permission requests are initiated together from a direct tap, compatible with iOS user activation.
- Only an ephemeral room secret is used for access; it must be generated/validated by PC server and not hardcoded in the repo.
- A browser-only controller DOES NOT provide a separate AirPlay display. Game is rendered by the TV browser.

## Установка PWA на iPhone

Открыть опубликованный GitHub Pages в Safari → «Поделиться» → «На экран Домой». Офлайн-демо работает после первого посещения. Датчики движения требуют явного разрешения по нажатию кнопки. Для подключения к ТВ требуется WSS-адрес игрового сервера из QR-кода.

## GitHub Pages

Settings → Pages → Deploy from a branch → main / (root). Установка через App Store не нужна.

## GitHub Pages diagnostics

If the site displays GitHub's `There isn't a GitHub Pages site here` page, open **Settings → Pages** and verify that the publishing source is **Deploy from a branch**, branch **main**, folder **/(root)**, then click **Save**. Check **Actions** for a successful `pages-build-deployment` run before testing the PWA. The controller files already live in the repository root.

## v0.2: adjustments after first iPhone screen recording

The first iPhone recording confirms motion permission, ~60 Hz readings, acceleration measurements, and hold/release throwing. It also showed steering saturating at ±100% and zero displayed rotation.

- Steering spans 70 degrees instead of 28; the displayed signed angle is the actual offset from calibrated center.
- When iOS reports no useful angular rate for the selected axis, spin uses recent orientation changes as an **arcade heuristic**, not a physical measurement of ball spin.
- Displayed angular-rate telemetry uses the same orientation-rate fallback.
- Service worker shell uses a new cache version with online-first assets and offline fallback.
- The JSON WebSocket protocol remains `v:1` and is unchanged.

Close and reopen the installed PWA to activate the new service worker. Look for **CONTROLLER V0.2**.
