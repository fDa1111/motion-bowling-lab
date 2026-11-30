/* Motion Bowling PWA installation and explicit update flow, v0.5 */
(() => {
  const status = document.getElementById('pwaStatus');
  const guide = document.getElementById('installGuide');
  const updateButton = document.getElementById('updateAppButton');
  const standalone = matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;
  const isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
    (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  const report = message => { if (status) status.textContent = message; };
  if (guide && isIOS && !standalone) guide.hidden = false;
  report(standalone ? 'PWA v0.5 установлено · офлайн-демо доступно · ↻ проверяет обновления'
    : isIOS ? 'Для установки открой Safari → Поделиться → На экран Домой'
    : 'Веб-контроллер v0.5 · можно установить как PWA');

  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.addEventListener('controllerchange', () => {
      report('Обновление установлено. Нажми ↻ наверху, чтобы открыть новую версию.');
    });
    window.addEventListener('load', async () => {
      try {
        const registration = await navigator.serviceWorker.register('./sw.js', { updateViaCache: 'none' });
        await registration.update();
      } catch (error) {
        report('Офлайн-обновление недоступно: ' + error.message);
      }
    });
    document.addEventListener('visibilitychange', async () => {
      if (!document.hidden) {
        try { const r = await navigator.serviceWorker.getRegistration(); await r?.update(); }
        catch { /* Play continues even when offline. */ }
      }
    });
  }
  updateButton?.addEventListener('click', async () => {
    if (updateButton.disabled) return;
    updateButton.disabled = true;
    report('Проверяем обновление приложения...');
    try {
      if ('serviceWorker' in navigator) {
        const r = await navigator.serviceWorker.getRegistration();
        await r?.update();
        if (r?.waiting) r.waiting.postMessage({ type: 'SKIP_WAITING' });
      }
    } catch {
      // Reload through the network even when the update check fails.
    }
    const url = new URL(location.href);
    url.searchParams.set('app_version', '0.5');
    url.searchParams.set('refresh', String(Date.now()));
    location.replace(url.href);
  });
})();
