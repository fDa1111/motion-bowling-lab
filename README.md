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

## v0.3: explicit iPhone PWA update recovery

An iPhone screen recording still showed the v0.1 sensor UI after v0.2 had been committed. This may be stale installed-PWA cache or deployment timing. Version 0.3 has:
- Versioned URLs for CSS, controller and core JavaScript, so previously cached v0.1 assets cannot be silently reused on network refresh.
- A visible **↻** button in the header for checking/installing updates and reopening the current URL with a fresh query.
- A new service worker cache (v5), pre-caching both ordinary and versioned files and using online-first with offline fallback.
- A visible `CONTROLLER V0.3` build marker.

If the installed PWA remains on v0.1, open `https://fda1111.github.io/motion-bowling-lab/?app_version=0.3` **in Safari**, not inside the installed icon. Verify the v0.3 marker. If the installed icon is still stale, remove that Home Screen shortcut and add the updated Safari page again. Future updates can be checked with the ↻ button. Do not force reload during an active online game.

The phone/PC WebSocket message format has **not** changed.

## v0.4: first real calibration pass (2026-11-30)

The third screen recording confirmed the new motion display at a steady 60 Hz, direction readings up to ~83 degrees and angular velocity up to ~245 degrees/sec. However all observed final throws showed **100% power and +100% spin**, so the original throw mapping was still saturated.

Changes:
- Power is calculated from a weighted peak **and** mean acceleration with a smooth exponential curve, not a formula that reaches 100% at typical phone motion.
- Spin primarily comes from recent **sideways wrist rotation**, estimated from orientation changes; forward-swing alpha rotation is only a reduced fallback, to avoid fake positive spin.
- Angular rate samples are discarded if orientation telemetry goes stale.
- Aim uses a wider 95° calibrated span to avoid clipping on ordinary hand turns.
- Added eight regression tests for signed spin, release timing, calibration and non-saturated power.
- Bumped versioned JS/CSS URLs and service worker cache to v6. No WebSocket protocol changes; server remains compatible with `v:1`.

Calibration is approximate and still needs a **real** iPhone retest. The goal is distinguishable weak/normal/strong throws and zero spin when no twist is performed. Extreme swings can still reach the upper limit.

## v0.5: independent three-axis diagnostics

After the third controlled iPhone test, the three visible throws were:
- #1: power 30%, aim −14%, spin +7%.
- #2: power 29%, aim +8%, spin +30%.
- #3: power 35%, aim −27%, spin −3%.

This confirms the reported sign can be negative, but **does not prove accurate wrist tracking** without a view of the physical motion. Keep the current power/aim/spin formulas unchanged until better evidence is available.

To separate side-to-side aiming from the actual wrist twist, v0.5 records the weighted signed orientation rates (alpha, beta, gamma) and raw motion rates (alpha, beta, gamma) over the last 300 milliseconds before a release. The collapsible **Диагностика поворота кисти · 3 оси** panel shows up to six throws. Tap **Скопировать диагностику** and paste the JSON into chat after testing three actions: straight, right twist, left twist. It contains no player name, room code, token, server address, or full-resolution long sensor history.

No changes to WebSocket messages or TV server protocol. Controller build v0.5, offline shell v7, ten unit tests.

## v0.6: isolate throwing, steering and spin from iPhone measured axes

First controlled three-throw diagnostic from a real iPhone in portrait orientation:

| Gesture | alpha (deg/s) | beta (deg/s) | gamma (deg/s) | v0.5 aim | v0.5 spin |
|---|---:|---:|---:|---:|---:|
| Straight | +0.6 | +176.1 | +17.3 | -0.008 | +0.053 |
| Right twist | -65.3 | +184.5 | +81.9 | +0.270 | +0.239 |
| Left twist | +84.8 | +199.0 | -109.0 | -0.441 | -0.333 |

**Interpretation, not absolute calibration:** beta appears to track forward swing; gamma follows lateral aiming; alpha varies in the opposite direction to the deliberate wrist twist while remaining approximately zero in the straight test.

Changes: strength continues from acceleration (unchanged); gamma only controls the calibrated aiming direction; the signed hook now uses **minus alpha angular rate**, with a ±10 deg/s dead zone and smoothed saturation. Beta and gamma do not influence spin. Sign convention was derived from the three user-labeled gestures and may need to be reversed for other holding orientations.

Another defect discovered from the user diagnostic: `motionDegPerSec` was `null` in all axes because the code read `event.rotationRate` through an `x,y,z` converter. The browser's `rotationRate` provides `alpha,beta,gamma`; v0.6 reads these correctly and shows native gyro measurements when available. The orientation-derived alpha signal continues to drive spin until physical testing verifies a native axis mapping.

WebSocket protocol remains v1 with `power`, `aim`, `spin` numbers. No server-side updates necessary. PWA cache v8. Fourteen source-level automated test cases define the intended behaviour; physical validation on iPhone/Hisense is still required.

Next field test: straight release, aimed right *without* twist, wrist twist right *without* changing target direction, then likewise left. This distinguishes coupling of yaw and wrist spin.


## v0.7: measured gyroscope beta isolates wrist spin

Fourth controlled diagnostic (same order as prescribed: straight, aiming right without twist, twist right, twist left):

| Gesture | Native beta (deg/s) | Old v0.6 spin |
|---|---:|---:|
| Straight | +17.0 | −1.2% |
| Aim right, no twist | +13.3 | +15.0% |
| Twist right | +264.8 | +8.9% |
| Twist left | −123.8 | −37.6% |

**In this specific grip**, native `rotationRate.beta` is the best observed signal for deliberate right/left twist, while orientation-alpha-derived spin produced false positives. The v0.7 spin estimator therefore prefers native beta with a ±30°/s dead zone, falling back to inverse orientation alpha only if native beta is unavailable. No change to the acceleration-based power mapping or the gamma-based release aim. Spin convention: right positive, left negative. To confirm it works on other phones, calibrate per grip later.

The experiment also reveals a separate unresolved aim problem: the *aim-right-only* gesture produced −5.8% rather than a positive offset, while *twist-right* produced +32.5% aim. We must not claim aim tracking is fixed by this update.

Version 0.7 adds a **diagnostic-only** `aimAngles` block with `gammaAtGrab`, `gammaAtRelease`, `gammaChanged`, `aimAtGrab`, `aimAtRelease` so the next tester can see whether camera-relative aim changes during the swing. No room token, server URL, or identity are copied. TV/WebSocket `v:1` wire protocol is unchanged.

Sixteen automated test cases cover aim, timing, movement noise, unavailable rates and the four user-labelled gestures. An independent Node.js sanity check also returned approximate v0.7 spins **0%, 0%, +68%, −38%** for the four measured native-beta averages. These are estimates from aggregate diagnostic values; actual streamed samples can produce different results. PWA offline cache is now `v9`.

Recommended next test: four controlled gestures at the same hold orientation, copy diagnostics again, and then connect the working motion controller to the TV server. Sensor-only testing cannot validate game feel, frame timing, or end-to-end lag.
