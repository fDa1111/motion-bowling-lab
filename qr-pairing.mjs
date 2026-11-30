/** QR pairing inside iOS PWA. No native app or system Camera redirect.
 * The fallback jsQR decoder is vendored under Apache-2.0. */
const $ = id => document.getElementById(id);

/** Accept only pairing URLs for THIS PWA (or explicit pairing JSON). */
export function parsePairingPayload(text, pageUrl) {
  if (typeof text !== 'string' || text.length > 8192) throw Error('QR содержит недопустимые данные.');
  const value = text.trim();
  if (!value) throw Error('QR-код пуст.');
  let server, room, token;
  if (value.startsWith('{')) {
    let data;
    try { data = JSON.parse(value); } catch { throw Error('Неверный формат QR-кода.'); }
    server = data.server;
    room = data.room;
    token = data.token;
  } else {
    let qrUrl, page;
    try { qrUrl = new URL(value); page = new URL(pageUrl); }
    catch { throw Error('QR должен содержать ссылку подключения к Motion Bowling.'); }
    if (qrUrl.protocol !== 'https:' || qrUrl.origin !== page.origin ||
        qrUrl.pathname.replace(/\/+$/, '') !== page.pathname.replace(/\/+$/, '')) {
      throw Error('QR относится к другому приложению или сайту.');
    }
    server = qrUrl.searchParams.get('server');
    room = qrUrl.searchParams.get('room');
    token = qrUrl.searchParams.get('token');
  }
  if (typeof server !== 'string') throw Error('В QR отсутствует адрес сервера.');
  let endpoint;
  try { endpoint = new URL(server); }
  catch { throw Error('В QR указан неправильный адрес сервера.'); }
  if (endpoint.protocol !== 'wss:' || !endpoint.hostname || endpoint.username || endpoint.password)
    throw Error('QR должен содержать безопасный сервер wss://.');
  if (endpoint.pathname === '/' || !endpoint.pathname) endpoint.pathname = '/ws';
  if (typeof room !== 'string' || !/^[A-Za-z0-9_-]{3,32}$/.test(room))
    throw Error('В QR указан неправильный код комнаты.');
  if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{12,128}$/.test(token))
    throw Error('Ключ комнаты в QR отсутствует или повреждён.');
  return { server: endpoint.toString(), room: room.toUpperCase(), token };
}

export function initQrPairing({ onPair }) {
  const overlay = $('qrOverlay'), video = $('qrVideo');
  const status = $('qrScanStatus'), input = $('qrLinkInput');
  const file = $('qrFileInput'), canvas = document.createElement('canvas');
  const context = canvas.getContext('2d', { willReadFrequently: true });
  let stream = null, raf = 0, busy = false, lastTick = 0, active = false;
  let nativeDetector = null;
  function setStatus(msg, error = false) {
    status.textContent = msg;
    status.classList.toggle('error', error);
  }
  function useCode(text) {
    let pairing;
    try { pairing = parsePairingPayload(text, location.href); }
    catch (error) { setStatus(error.message, true); return false; }
    onPair(pairing);
    close();
    return true;
  }
  function close() {
    active = false;
    if (raf) cancelAnimationFrame(raf);
    raf = 0;
    if (stream) stream.getTracks().forEach(track => track.stop());
    stream = null;
    video.pause();
    video.srcObject = null;
    overlay.hidden = true;
  }
  function decodeFrame(source, width, height) {
    if (typeof window.jsQR !== 'function' || !context) return null;
    // 640px is ample for on-screen QR and lighter on Safari than full HD.
    const scale = Math.min(1, 640 / Math.max(width, height));
    canvas.width = Math.max(1, Math.floor(width * scale));
    canvas.height = Math.max(1, Math.floor(height * scale));
    context.drawImage(source, 0, 0, canvas.width, canvas.height);
    const data = context.getImageData(0, 0, canvas.width, canvas.height);
    return window.jsQR(data.data, data.width, data.height, { inversionAttempts: 'attemptBoth' })?.data ?? null;
  }
  async function scanLoop(time) {
    if (!active || busy) return;
    if (time - lastTick < 140) { raf = requestAnimationFrame(scanLoop); return; }
    lastTick = time; busy = true;
    try {
      if (video.readyState >= 2 && video.videoWidth > 0) {
        let payload = null;
        if (nativeDetector) {
          try {
            const codes = await nativeDetector.detect(video);
            payload = codes.find(c => typeof c.rawValue === 'string')?.rawValue ?? null;
          } catch { nativeDetector = null; }
        }
        if (!payload) payload = decodeFrame(video, video.videoWidth, video.videoHeight);
        if (payload && useCode(payload)) return;
      }
    } catch (error) {
      setStatus('Не удалось прочитать QR: ' + error.message, true);
    } finally { busy = false; }
    if (active) raf = requestAnimationFrame(scanLoop);
  }
  async function open() {
    if (active) return;
    overlay.hidden = false;
    active = true;
    setStatus('Запрашиваем доступ к камере…');
    if (!navigator.mediaDevices?.getUserMedia) {
      setStatus('Камера недоступна. Открой PWA по HTTPS или вставь ссылку вручную.', true);
      return;
    }
    try {
      stream = await navigator.mediaDevices.getUserMedia({
        audio: false, video: { facingMode: { ideal: 'environment' }, width: { ideal: 1280 }, height: { ideal: 720 } }
      });
      if (!active) { stream.getTracks().forEach(t => t.stop()); stream = null; return; }
      video.srcObject = stream;
      video.muted = true;
      video.playsInline = true;
      await video.play();
      const isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
        (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
      // WebKit BarcodeDetector is behind a flag / inconsistent on iOS.
      // Prefer our bundled jsQR there; Chromium can use native detection.
      if (!isIOS && 'BarcodeDetector' in window) {
        try {
          const supported = await BarcodeDetector.getSupportedFormats();
          if (supported.includes('qr_code')) nativeDetector = new BarcodeDetector({ formats: ['qr_code'] });
        } catch { /* Fall back to bundled jsQR. */ }
      }
      if (!nativeDetector && typeof window.jsQR !== 'function') {
        setStatus('Не загружен декодер QR. Проверь интернет и обнови PWA.', true);
        return;
      }
      setStatus('Наведи камеру на QR-код на телевизоре.');
      raf = requestAnimationFrame(scanLoop);
    } catch (error) {
      if (!active) return;
      const detail = error?.name === 'NotAllowedError'
        ? 'Нет доступа к камере. Разреши камеру для этого сайта в настройках iPhone.'
        : error?.name === 'NotFoundError'
          ? 'Камера не найдена.'
          : 'Не удалось включить камеру: ' + (error?.message || 'неизвестная ошибка');
      setStatus(detail, true);
    }
  }
  async function useFile(selected) {
    if (!selected) return;
    setStatus('Читаем QR с изображения…');
    const img = new Image();
    const blob = URL.createObjectURL(selected);
    try {
      await new Promise((resolve, reject) => {
        img.onload = resolve; img.onerror = reject; img.src = blob;
      });
      if (!context || typeof window.jsQR !== 'function') throw Error('Декодер QR не загружен.');
      const payload = decodeFrame(img, img.naturalWidth, img.naturalHeight);
      if (!payload) setStatus('QR-код на изображении не найден. Попробуй более чёткий снимок.', true);
      else useCode(payload);
    } catch (error) { setStatus(error.message, true); }
    finally { URL.revokeObjectURL(blob); file.value = ''; }
  }
  $('scanQrButton').addEventListener('click', open);
  $('closeQrButton').addEventListener('click', close);
  $('qrApplyLink').addEventListener('click', () => {
    if (!useCode(input.value)) input.focus();
  });
  $('qrPasteClipboard').addEventListener('click', async () => {
    try {
      const value = await navigator.clipboard.readText();
      input.value = value;
      useCode(value);
    } catch {
      setStatus('Вставка из буфера недоступна. Вставь ссылку в поле вручную.', true);
      input.focus();
    }
  });
  file.addEventListener('change', () => useFile(file.files?.[0]));
  overlay.addEventListener('click', e => { if (e.target === overlay) close(); });
  document.addEventListener('visibilitychange', () => { if (document.hidden) close(); });
  window.addEventListener('pagehide', close);
  return { close, apply: useCode };
}
