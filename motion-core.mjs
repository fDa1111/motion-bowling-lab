/** Pure, testable motion-to-game conversions. Arcade heuristic, not real velocity. */
export const clamp = (n, min, max) => Math.min(max, Math.max(min, n));
export const round = (n, d = 2) => Number(n.toFixed(d));
export const magnitude = v => v && [v.x,v.y,v.z].every(Number.isFinite) ? Math.hypot(v.x,v.y,v.z) : 0;
/** DeviceMotionEvent.rotationRate exposes alpha/beta/gamma, NOT x/y/z. */
export const rotationRateVector = v => Object.fromEntries(['alpha','beta','gamma'].map(
  axis => [axis, Number.isFinite(v?.[axis]) ? v[axis] : null]));
export const rotationMagnitude = v => {
  if (!v || ![v.alpha,v.beta,v.gamma].some(Number.isFinite)) return 0;
  return Math.hypot(...[v.alpha,v.beta,v.gamma].map(n => Number.isFinite(n) ? n : 0));
};
export const angleDifference = (value, base) => ((value - base + 540) % 360) - 180;
export const normalizedAim = (gamma, centerGamma) => {
  if (!Number.isFinite(gamma) || !Number.isFinite(centerGamma)) return 0;
  return round(clamp(angleDifference(gamma, centerGamma) / 95, -1, 1), 3);
};
export function estimateThrow(samples, releasedAt, gamma, centerGamma) {
  const recent = samples.filter(s => Number.isFinite(s.t) && s.t <= releasedAt && releasedAt - s.t <= 750);
  let weightedPeak = 0, rawPeak = 0, weightedSum = 0, weightSum = 0, twist = 0, twistWeight = 0;
  for (const s of recent) {
    const age = releasedAt - s.t;
    const weight = Math.exp(-age / 220);
    const accel = clamp(magnitude(s.accel), 0, 80);
    rawPeak = Math.max(rawPeak, accel);
    weightedPeak = Math.max(weightedPeak, accel * weight);
    weightedSum += accel * weight;
    weightSum += weight;
    if (age <= 220) {
      // On the tested iPhone grip, native rotationRate.beta separated a real
      // wrist twist (right +264.8, left -123.8 deg/s) from straight and
      // right-aim-only swings (+17 and +13.3 deg/s). Keep aim on gamma.
      // Orientation-derived -alpha is a fallback ONLY if native beta is absent.
      const nativeBeta = s.rotation?.beta;
      const fallbackAlpha = s.orientationRates?.alpha;
      const useNative = Number.isFinite(nativeBeta);
      const rate = useNative ? nativeBeta : Number.isFinite(fallbackAlpha) ? -fallbackAlpha : null;
      if (Number.isFinite(rate)) {
        const threshold = useNative ? 30 : 15;
        const limited = clamp(rate, -360, 360);
        const deadzone = Math.sign(limited) * Math.max(0, Math.abs(limited) - threshold);
        twist += deadzone * weight;
        twistWeight += weight;
      }
    }
  }
  const weightedMean = weightSum ? weightedSum / weightSum : 0;
  const intensity = Math.max(0, weightedPeak * 0.55 + weightedMean * 0.45 - 1.5);
  // Smooth response: normal swings no longer hit 100% from a single spike.
  const power = recent.length ? clamp(0.04 + 0.92 * -Math.expm1(-intensity / 20), 0.04, 0.97) : 0.04;
  const angularRate = twistWeight ? twist / twistWeight : 0;
  const spin = clamp(Math.tanh(angularRate / 175) * 0.78, -0.8, 0.8);
  return { power: round(power, 3), aim: normalizedAim(gamma, centerGamma), spin: round(spin, 3),
    features: { rawPeakAcceleration: round(rawPeak), weightedPeakAcceleration: round(weightedPeak),
      weightedMeanAcceleration: round(weightedMean), sampleCount: recent.length } };
}


/** Diagnostic only: weighted signed rates during the last 300 ms before release.
 *  This data never enters the TV/WebSocket wire protocol. */
export function summarizeAxes(samples, releasedAt) {
  const recent = samples.filter(s => Number.isFinite(s.t) && s.t <= releasedAt && releasedAt - s.t <= 300);
  const summarize = property => Object.fromEntries(['alpha', 'beta', 'gamma'].map(axis => {
    let sum = 0, total = 0;
    for (const sample of recent) {
      const v = sample[property]?.[axis];
      if (!Number.isFinite(v)) continue;
      const weight = Math.exp(-(releasedAt - sample.t) / 150);
      sum += v * weight;
      total += weight;
    }
    return [axis, total ? round(sum / total, 1) : null];
  }));
  return { samples: recent.length, orientationDegPerSec: summarize('orientationRates'),
    motionDegPerSec: summarize('rotation') };
}
