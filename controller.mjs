import { estimateThrow, magnitude, normalizedAim, angleDifference, clamp, round, summarizeAxes, rotationRateVector, rotationMagnitude } from './motion-core.mjs?v=0.8';
import { initQrPairing } from './qr-pairing.mjs?v=0.8';

const $ = id => document.getElementById(id);
const el = {
  badge: $('connectionBadge'), join: $('joinPanel'), controller: $('controllerPanel'),
  name: $('nameInput'), server: $('serverInput'), room: $('roomInput'), token: $('tokenInput'),
  connect: $('connectButton'), demo: $('demoButton'), joinHint: $('joinHint'),
  permission: $('permissionButton'), recenter: $('recenterButton'), sensorNote: $('sensorNote'),
  player: $('playerDescription'), aimLabel: $('aimLabel'), aimMarker: $('aimMarker'),
  accel: $('accelDisplay'), rotation: $('rotationDisplay'), hz: $('sensorHz'),
  hold: $('holdButton'), holdLabel: $('holdLabel'), turn: $('turnInfo'),
  simulate: $('simulateButton'), disconnect: $('disconnectButton'),
  powerResult: $('powerResult'), aimResult: $('aimResult'), spinResult: $('spinResult'),
  throwCount: $('throwCount'), resultHint: $('resultHint'),
  diagnostics: $('diagnosticsOutput'), copyDiagnostics: $('copyDiagnostics')
};

const state = {
  mode: 'offline', ws: null, joined: false, playerId: null, playerNumber: null,
  yourTurn: true, room: '', name: '', seq: 0, throws: 0, permission: 'unknown',
  orientation: { alpha: null, beta: null, gamma: null }, centerGamma: 0,
  lastOrientationAt: 0, orientationAngularRate: 0,
  orientationRates: { alpha: 0, beta: 0, gamma: 0 }, diagnosticsHistory: [],
  acceleration: { x: 0, y: 0, z: 0 }, rotation: { alpha: null, beta: null, gamma: null },
  sensorEvents: 0, sensorClock: performance.now(), sensorHz: 0, hasSensorData: false,
  holding: false, activePointer: null, holdStartOrientation: null, samples: [], lastMotionSent: 0, lastRender: 0
};
let handshakeTimer;
let noteTimer;

function setBadge(label, kind = '') {
  el.badge.className = `status ${kind}`;
  el.badge.querySelector('span').textContent = label;
}
function note(text, kind = '') {
  el.sensorNote.textContent = text;
  el.sensorNote.className = `sensor-note ${kind}`;
}
function joinHint(text, error = false) {
  el.joinHint.textContent = text;
  el.joinHint.style.color = error ? 'var(--error)' : '';
}
function enterController() {
  el.join.hidden = true;
  el.controller.hidden = false;
  const suffix = state.mode === 'demo' ? ' · локальный тест' : ` · комната ${state.room}`;
  el.player.textContent = `${state.name || 'Игрок'}${suffix}`;
  updateTurn();
}
function updateTurn() {
  const enabled = state.mode === 'demo' || (state.mode === 'online' && state.joined && state.yourTurn);
  el.hold.disabled = !enabled;
  el.simulate.disabled = !enabled;
  el.turn.textContent = !enabled ? 'Ожидай своей очереди или подключения' :
    (state.mode === 'demo' ? 'Локальный тест · телевизор не подключён' : 'Твой ход · держи телефон крепко');
}
function resetUI() {
  if (state.holding) cancelHold('Отключение');
  state.mode = 'offline'; state.joined = false; state.playerId = null;
  state.playerNumber = null; state.yourTurn = true; state.samples = [];
  el.controller.hidden = true; el.join.hidden = false;
  el.connect.disabled = false;
  setBadge('Не подключён');
}
function send(message) {
  if (state.mode !== 'online' || !state.joined || !state.ws || state.ws.readyState !== WebSocket.OPEN) return false;
  try { state.ws.send(JSON.stringify({ v: 1, ...message })); return true; }
  catch { return false; }
}
function validateServer(input) {
  const url = new URL(input.trim());
  const isLocalDev = ['localhost', '127.0.0.1'].includes(location.hostname);
  if (url.protocol !== 'wss:' && !(isLocalDev && url.protocol === 'ws:')) {
    throw new Error('GitHub Pages требует адрес wss:// (защищённый WebSocket).');
  }
  if (!url.hostname || url.username || url.password) throw new Error('Неверный адрес сервера.');
  if (url.pathname === '/' || !url.pathname) url.pathname = '/ws';
  return url.toString();
}
function connect() {
  if (state.mode === 'online' || state.mode === 'connecting') return;
  let address;
  try { address = validateServer(el.server.value); }
  catch (err) { joinHint(err.message, true); return; }
  const room = el.room.value.trim().toUpperCase();
  const token = el.token.value.trim();
  const name = el.name.value.trim().slice(0, 24) || 'Игрок';
  if (!/^[A-Z0-9_-]{3,32}$/.test(room)) { joinHint('Комната: от 3 до 32 латинских букв, цифр, _ или -.', true); return; }
  if (!/^[A-Za-z0-9_-]{12,128}$/.test(token)) { joinHint('Нужен действующий ключ из QR-кода телевизора.', true); return; }
  state.mode = 'connecting'; state.room = room; state.name = name;
  state.yourTurn = true; state.joined = false;
  el.connect.disabled = true;
  joinHint('Открываем защищённое соединение…');
  setBadge('Подключение', 'warn');
  let socket;
  try { socket = new WebSocket(address); }
  catch (err) { resetUI(); joinHint(`Ошибка WebSocket: ${err.message}`, true); return; }
  state.ws = socket;
  handshakeTimer = setTimeout(() => {
    if (state.ws === socket && !state.joined) { socket.close(); joinHint('Сервер не подтвердил подключение за 10 секунд.', true); }
  }, 10000);
  socket.addEventListener('open', () => {
    if (state.ws !== socket) return;
    socket.send(JSON.stringify({ v: 1, type: 'join', room, token, name, client: 'pwa',
      capabilities: { motion: state.permission === 'granted' } }));
    joinHint('Ожидаем подтверждения комнаты…');
  });
  socket.addEventListener('message', event => {
    if (state.ws !== socket) return;
    let data;
    try { data = JSON.parse(event.data); }
    catch { return; }
    if (!data || typeof data.type !== 'string') return;
    switch (data.type) {
      case 'welcome':
        if (data.v !== 1 || !data.playerId) { joinHint('Сервер прислал несовместимый welcome.', true); socket.close(); return; }
        clearTimeout(handshakeTimer);
        state.joined = true; state.mode = 'online';
        state.playerId = String(data.playerId); state.playerNumber = data.playerNumber ?? null;
        state.yourTurn = typeof data.yourTurn === 'boolean' ? data.yourTurn : true;
        state.throws = 0; state.diagnosticsHistory = []; renderDiagnostics();
        setBadge('На связи', 'good');
        enterController();
        note(state.permission === 'granted' ? 'Разрешение получено. Двигай телефон и смотри показания.' : 'Разреши доступ к движению, чтобы считывать бросок.', state.permission === 'granted' ? 'good' : '');
        break;
      case 'state':
        if (typeof data.yourTurn === 'boolean') state.yourTurn = data.yourTurn;
        else if (typeof data.activePlayerId === 'string') state.yourTurn = data.activePlayerId === state.playerId;
        if (state.holding && !state.yourTurn) cancelHold('Ход завершён');
        updateTurn();
        break;
      case 'throw-result':
        if (!data.playerId || data.playerId === state.playerId) {
          if (typeof data.pins === 'number') el.resultHint.textContent = `Результат на ТВ: сбито ${data.pins} кеглей.`;
          else el.resultHint.textContent = 'Сервер подтвердил бросок.';
        }
        break;
      case 'pong': break;
      case 'error':
        if (!state.joined) { joinHint(String(data.message || 'Ошибка входа').slice(0, 160), true); socket.close(); }
        else note(String(data.message || 'Ошибка сервера').slice(0, 160), 'error');
        break;
      default: break;
    }
  });
  socket.addEventListener('error', () => {
    if (state.ws === socket && !state.joined) {
      joinHint('WSS-соединение не установлено. Проверь работу туннеля (Serveo/Cloudflare), корректность /ws и отсутствие страницы предупреждения Serveo.', true);
    }
  });
  socket.addEventListener('close', () => {
    if (state.ws !== socket) return;
    clearTimeout(handshakeTimer);
    state.ws = null;
    if (state.joined) {
      state.joined = false; state.mode = 'offline';
      if (state.holding) cancelHold('Соединение потеряно');
      setBadge('Нет связи', 'error');
      note('Связь с сервером потеряна. Нажми «Отключиться» и подключись повторно.', 'error');
      updateTurn();
    } else {
      resetUI();
      if (!el.joinHint.textContent || el.joinHint.textContent.includes('Ожидаем'))
        joinHint('Сервер закрыл WebSocket до подтверждения входа. Проверь URL /ws, туннель и журнал сервера.', true);
    }
  });
}
function startDemo() {
  state.mode = 'demo'; state.name = el.name.value.trim().slice(0, 24) || 'Игрок';
  state.room = 'DEMO'; state.throws = 0; state.yourTurn = true;
  state.diagnosticsHistory = []; renderDiagnostics();
  state.playerId = 'demo-player'; state.joined = true;
  setBadge('Демо-режим', 'warn');
  enterController();
  note(state.permission === 'granted' ? 'Датчики активны. Можно проверить замах.' : 'Для проверки замаха сначала разреши датчики.', state.permission === 'granted' ? 'good' : '');
}
function disconnect() {
  clearTimeout(handshakeTimer);
  const socket = state.ws;
  state.ws = null;
  if (socket) try { socket.close(1000, 'Player left'); } catch {}
  resetUI();
  joinHint('Отключено. Можно подключить новый сеанс.');
}
async function requestSensors() {
  // Call BOTH requests synchronously inside the user's click gesture (before await).
  let motionRequest, orientationRequest;
  try {
    motionRequest = (typeof DeviceMotionEvent !== 'undefined' && typeof DeviceMotionEvent.requestPermission === 'function')
      ? DeviceMotionEvent.requestPermission() : Promise.resolve(typeof DeviceMotionEvent !== 'undefined' ? 'granted' : 'unsupported');
    orientationRequest = (typeof DeviceOrientationEvent !== 'undefined' && typeof DeviceOrientationEvent.requestPermission === 'function')
      ? DeviceOrientationEvent.requestPermission() : Promise.resolve(typeof DeviceOrientationEvent !== 'undefined' ? 'granted' : 'unsupported');
  } catch (err) { state.permission = 'denied'; note(`Разрешение не получено: ${err.message}`, 'error'); return; }
  const results = await Promise.allSettled([motionRequest, orientationRequest]);
  const allowed = results.map(x => x.status === 'fulfilled' ? x.value : 'denied');
  if (allowed.every(x => x === 'granted')) {
    state.permission = 'granted';
    note('Разрешение выдано. Подвигай телефоном: числа должны изменяться.', 'good');
    el.permission.textContent = 'Датчики разрешены ✓';
    send({ type: 'capabilities', motion: true });
    if (!state.hasSensorData) {
      clearTimeout(noteTimer);
      noteTimer = setTimeout(() => {
        if (!state.hasSensorData && state.permission === 'granted') {
          note('Доступ разрешён, но показания не поступают. Проверь Safari, настройки движения и активность вкладки.', 'error');
        }
      }, 3000);
    }
  } else {
    state.permission = 'denied';
    note(`Датчики недоступны (motion: ${allowed[0]}, orientation: ${allowed[1]}). Для полного теста нужен Safari и HTTPS.`, 'error');
  }
}
function recenter() {
  if (!Number.isFinite(state.orientation.gamma)) {
    note('Сначала разреши датчики и дождись изменения показаний ориентации.', 'error'); return;
  }
  state.centerGamma = state.orientation.gamma;
  note(`Центр установлен. Текущий наклон ${round(state.centerGamma, 1)}°.`, 'good');
  renderSensor(true);
}
function sensorVector(v) {
  if (!v) return { x: 0, y: 0, z: 0 };
  return Object.fromEntries(['x', 'y', 'z'].map(k => [k, typeof v[k] === 'number' && Number.isFinite(v[k]) ? v[k] : 0]));
}
window.addEventListener('deviceorientation', event => {
  const now = performance.now();
  const previousAt = state.lastOrientationAt;
  const old = { ...state.orientation };
  const dt = now - previousAt;
  let hasAny = false;
  for (const axis of ['alpha', 'beta', 'gamma']) {
    const value = event[axis];
    if (!Number.isFinite(value)) continue;
    hasAny = true;
    state.orientation[axis] = value;
    if (previousAt > 0 && Number.isFinite(old[axis]) && dt >= 8 && dt <= 160) {
      const rate = clamp(angleDifference(value, old[axis]) * 1000 / dt, -360, 360);
      state.orientationRates[axis] = round(state.orientationRates[axis] * 0.4 + rate * 0.6, 2);
    } else if (dt > 160) {
      state.orientationRates[axis] = 0;
    }
  }
  if (hasAny) {
    state.hasSensorData = true;
    clearTimeout(noteTimer);
    state.lastOrientationAt = now;
  }
  // Keep the existing gameplay spin estimator unchanged in v0.5.
  state.orientationAngularRate = state.orientationRates.gamma;
  renderSensor();
});
window.addEventListener('devicemotion', event => {
  state.acceleration = sensorVector(event.acceleration);
  state.rotation = rotationRateVector(event.rotationRate);
  const now = performance.now();
  state.sensorEvents++;
  state.hasSensorData = true;
  clearTimeout(noteTimer);
  if (now - state.sensorClock >= 1000) {
    state.sensorHz = Math.round(state.sensorEvents * 1000 / (now - state.sensorClock));
    state.sensorClock = now; state.sensorEvents = 0;
  }
  if (state.holding) {
    state.samples.push({ t: now, accel: { ...state.acceleration }, rotation: { ...state.rotation },
      orientationRate: (state.lastOrientationAt && now - state.lastOrientationAt <= 120) ? state.orientationAngularRate : null,
      orientationRates: (state.lastOrientationAt && now - state.lastOrientationAt <= 120) ? { ...state.orientationRates } : null });
    if (state.samples.length > 100) state.samples.shift();
    if (now - state.lastMotionSent >= 50) {
      state.lastMotionSent = now;
      send({ type: 'motion', seq: ++state.seq, t: Date.now(),
        aim: normalizedAim(state.orientation.gamma, state.centerGamma),
        accel: round(magnitude(state.acceleration)), gyro: round(Math.max(rotationMagnitude(state.rotation), Math.abs(state.orientationAngularRate))), holding: true });
    }
  }
  renderSensor();
});
function renderSensor(force = false) {
  const now = performance.now();
  if (!force && now - state.lastRender < 65) return;
  state.lastRender = now;
  const angle = Number.isFinite(state.orientation.gamma) ?
    round(angleDifference(state.orientation.gamma, state.centerGamma), 1) : 0;
  const normalized = normalizedAim(state.orientation.gamma, state.centerGamma);
  el.aimLabel.textContent = `${angle > 0 ? '+' : ''}${angle.toFixed(1)}°`;
  el.aimMarker.style.left = `calc(${(50 + normalized * 45).toFixed(1)}% - 11px)`;
  el.accel.textContent = magnitude(state.acceleration).toFixed(1);
  el.rotation.textContent = Math.round(Math.max(rotationMagnitude(state.rotation), Math.abs(state.orientationAngularRate))).toString();
  el.hz.textContent = String(state.sensorHz);
}
function startHold(event) {
  if (state.holding || el.hold.disabled || !(state.mode === 'demo' || state.joined)) return;
  if (event.isPrimary === false) return;
  event.preventDefault();
  state.holding = true;
  state.activePointer = event.pointerId;
  state.samples = [];
  state.lastMotionSent = 0;
  state.holdStartOrientation = {
    gamma: Number.isFinite(state.orientation.gamma) ? state.orientation.gamma : null,
    centerGamma: state.centerGamma
  };
  el.hold.classList.add('holding');
  el.holdLabel.textContent = 'ДЕРЖИ · ЗАМАХ';
  try { el.hold.setPointerCapture(event.pointerId); } catch {}
  send({ type: 'grab', seq: ++state.seq, t: Date.now() });
}
function stopHold(event) {
  if (!state.holding || state.activePointer !== event.pointerId) return;
  event.preventDefault();
  state.holding = false;
  state.activePointer = null;
  el.hold.classList.remove('holding');
  el.holdLabel.textContent = 'ЗАЖМИ ШАР';
  const releasedAt = performance.now();
  const result = estimateThrow(state.samples, releasedAt, state.orientation.gamma, state.centerGamma);
  const grabGamma = state.holdStartOrientation?.gamma;
  const releaseGamma = state.orientation.gamma;
  const angles = {
    gammaAtGrab: Number.isFinite(grabGamma) ? round(grabGamma, 1) : null,
    gammaAtRelease: Number.isFinite(releaseGamma) ? round(releaseGamma, 1) : null,
    gammaChanged: Number.isFinite(grabGamma) && Number.isFinite(releaseGamma)
      ? round(angleDifference(releaseGamma, grabGamma), 1) : null,
    aimAtGrab: Number.isFinite(grabGamma) ? normalizedAim(grabGamma, state.centerGamma) : null,
    aimAtRelease: result.aim
  };
  emitThrow(result, false, summarizeAxes(state.samples, releasedAt), angles);
  state.holdStartOrientation = null;
}
function cancelHold(reason = '') {
  if (!state.holding) return;
  state.holding = false;
  state.activePointer = null;
  state.samples = [];
  state.holdStartOrientation = null;
  el.hold.classList.remove('holding');
  el.holdLabel.textContent = 'ЗАЖМИ ШАР';
  send({ type: 'cancel', seq: ++state.seq, t: Date.now() });
  if (reason) el.resultHint.textContent = `Бросок отменён: ${reason}.`;
}
function renderDiagnostics() {
  el.diagnostics.textContent = state.diagnosticsHistory.length
    ? JSON.stringify({ version: '0.7', description: 'Native gyro beta spin; gamma aim at grab/release; signed rates over last 300ms; no room credentials',
      throws: state.diagnosticsHistory }, null, 2)
    : 'Пока нет записанных бросков. Выполни три броска для сравнения осей.';
}
function emitThrow(result, simulated, axisDiagnostics = null, aimAngles = null) {
  state.throws++;
  state.diagnosticsHistory.push({
    throw: state.throws, simulated,
    power: result.power, aim: result.aim, spin: result.spin,
    axes: axisDiagnostics ?? { simulated: true },
    aimAngles,
    sampleCount: result.features?.sampleCount ?? 0
  });
  if (state.diagnosticsHistory.length > 6) state.diagnosticsHistory.shift();
  renderDiagnostics();
  el.throwCount.textContent = `№ ${state.throws}`;
  el.powerResult.textContent = `${Math.round(result.power * 100)}%`;
  el.aimResult.textContent = `${result.aim > 0 ? '+' : ''}${Math.round(result.aim * 100)}%`;
  el.spinResult.textContent = `${result.spin > 0 ? '+' : ''}${Math.round(result.spin * 100)}%`;
  const success = send({ type: 'throw', seq: ++state.seq, t: Date.now(),
    power: result.power, aim: result.aim, spin: result.spin, features: result.features, simulated });
  el.resultHint.textContent = state.mode === 'demo' ? 'Локальный бросок рассчитан, данные никуда не передавались.' :
    success ? 'Бросок отправлен на сервер. Смотри телевизор.' : 'Не удалось отправить бросок. Проверь соединение.';
  if (navigator.vibrate) navigator.vibrate(25);
}
function simulateThrow() {
  if (el.simulate.disabled) return;
  emitThrow({ power: 0.68, aim: 0.12, spin: 0.08,
    features: { rawPeakAcceleration: 11, weightedPeakAcceleration: 9.8, weightedMeanAcceleration: 5.1, sampleCount: 24 } }, true);
}
const query = new URLSearchParams(location.search);
el.server.value = query.get('server') || '';
el.room.value = query.get('room') || '';
el.token.value = query.get('token') || '';
el.name.value = localStorage.getItem('motion-bowling-name') || 'Игрок';
if (el.server.value && el.room.value && el.token.value) joinHint('QR-код считан. Введи имя и нажми «Подключиться».');
el.name.addEventListener('change', () => localStorage.setItem('motion-bowling-name', el.name.value.trim().slice(0, 24)));
initQrPairing({
  onPair(pair) {
    el.server.value = pair.server;
    el.room.value = pair.room;
    el.token.value = pair.token;
    joinHint('QR считан внутри приложения. Поля заполнены. Теперь нажми «Подключиться к телевизору».');
    el.connect.focus();
  }
});
el.connect.addEventListener('click', connect);
el.demo.addEventListener('click', startDemo);
el.permission.addEventListener('click', requestSensors);
el.recenter.addEventListener('click', recenter);
el.disconnect.addEventListener('click', disconnect);
el.simulate.addEventListener('click', simulateThrow);
el.copyDiagnostics.addEventListener('click', async () => {
  try {
    await navigator.clipboard.writeText(el.diagnostics.textContent);
    el.copyDiagnostics.textContent = 'Скопировано ✓';
  } catch {
    el.copyDiagnostics.textContent = 'Не удалось скопировать · выдели данные вручную';
  }
});
el.hold.addEventListener('pointerdown', startHold);
el.hold.addEventListener('pointerup', stopHold);
el.hold.addEventListener('pointercancel', () => cancelHold('Жест прерван'));
el.hold.addEventListener('lostpointercapture', () => {
  if (state.holding) cancelHold('Потеряно касание');
});
window.addEventListener('blur', () => cancelHold('Приложение потеряло фокус'));
document.addEventListener('visibilitychange', () => {
  if (document.hidden) cancelHold('Экран заблокирован или вкладка скрыта');
});
window.addEventListener('pagehide', () => {
  if (state.ws) try { state.ws.close(1000, 'Page hidden'); } catch {}
});
setInterval(() => {
  if (state.mode === 'online') send({ type: 'ping', t: Date.now() });
}, 20000);
renderSensor(true);