import test from 'node:test';
import assert from 'node:assert/strict';
import {angleDifference,normalizedAim,estimateThrow,summarizeAxes} from '../motion-core.mjs';
const sample = (t,accel,rate=0) => ({t,accel:{x:accel,y:0,z:0},rotation:{alpha:180,beta:0,gamma:0},orientationRate:rate});
test('aim calibrates and avoids premature hard stops',()=>{
 assert.equal(normalizedAim(10,10),0);
 assert.equal(normalizedAim(29,10),0.2);
 assert.equal(angleDifference(2,358),4);
 assert.ok(normalizedAim(83,0)<1);
 assert.equal(normalizedAim(150,0),1);
});
test('no readings give a near-zero throw and no spin',()=>{
 const r=estimateThrow([],1000,0,0);assert.equal(r.power,.04);assert.equal(r.spin,0);assert.equal(r.features.sampleCount,0);
});
test('power is monotonic and does not saturate on normal motion',()=>{
 const low=estimateThrow([sample(980,3)],1000,0,0);
 const med=estimateThrow([sample(980,17)],1000,0,0);
 const high=estimateThrow([sample(980,29)],1000,0,0);
 assert.ok(low.power<med.power && med.power<high.power);
 assert.ok(high.power<.9);
});
test('old swing peak is discounted when release is late',()=>{
 const s=[sample(350,20)];assert.ok(estimateThrow(s,400,0,0).power>estimateThrow(s,950,0,0).power);
});
test('spin uses sideways orientation and is signed',()=>{
 const neg=estimateThrow([sample(980,9,-210)],1000,0,0);
 const pos=estimateThrow([sample(980,9,210)],1000,0,0);
 assert.ok(neg.spin<-.4 && pos.spin>.4);
 assert.ok(neg.spin>-.8 && pos.spin<.8);
});
test('no twist avoids invented spin even during forward motion',()=>{
 const r=estimateThrow([sample(980,9,0)],1000,0,0);
 assert.equal(r.spin,0);
});
test('gamma-rate fallback works without orientation stream',()=>{
 const s=[{t:990,accel:{x:8,y:0,z:0},rotation:{alpha:200,gamma:-120},orientationRate:null}];
 assert.ok(estimateThrow(s,1000,0,0).spin<0);
});
test('alpha-only fallback is intentionally weak',()=>{
 const s=[{t:990,accel:{x:8,y:0,z:0},rotation:{alpha:200,gamma:0},orientationRate:null}];
 const r=estimateThrow(s,1000,0,0);
 assert.ok(r.spin>0 && r.spin<.2);
});

test('three-axis diagnostic preserves signed rates in release window',()=>{
 const samples=[
   {t:900,orientationRates:{alpha:20,beta:-25,gamma:50},rotation:{alpha:8,beta:-12,gamma:26}},
   {t:930,orientationRates:{alpha:40,beta:-35,gamma:70},rotation:{alpha:16,beta:-18,gamma:30}}
 ];
 const d=summarizeAxes(samples,1000);
 assert.equal(d.samples,2);
 assert.ok(d.orientationDegPerSec.alpha>0);
 assert.ok(d.orientationDegPerSec.beta<0);
 assert.ok(d.motionDegPerSec.gamma>0);
});
test('diagnostics exclude stale events and tolerate missing axes',()=>{
 const d=summarizeAxes([
   {t:500,orientationRates:{gamma:300},rotation:{alpha:300}},
   {t:980,orientationRates:{gamma:-12},rotation:{beta:-20}}
 ],1000);
 assert.equal(d.samples,1);
 assert.equal(d.orientationDegPerSec.alpha,null);
 assert.equal(d.orientationDegPerSec.gamma,-12);
 assert.equal(d.motionDegPerSec.beta,-20);
});
