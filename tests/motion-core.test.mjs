import test from 'node:test';
import assert from 'node:assert/strict';
import {
  angleDifference,normalizedAim,estimateThrow,summarizeAxes,
  rotationRateVector,rotationMagnitude
} from '../motion-core.mjs';
const sample=(t,accel,alpha=0,beta=180,gamma=0)=>({
 t,accel:{x:accel,y:0,z:0},
 rotation:{alpha:15,beta:180,gamma:80},
 orientationRates:{alpha,beta,gamma}
});
test('aim calibration is based only on gamma',()=>{
 assert.equal(normalizedAim(10,10),0);
 assert.equal(normalizedAim(29,10),0.2);
 assert.equal(angleDifference(2,358),4);
 assert.ok(normalizedAim(83,0)<1);
 assert.equal(normalizedAim(150,0),1);
});
test('no readings mean low power and zero spin',()=>{
 const r=estimateThrow([],1000,0,0);
 assert.equal(r.power,.04);assert.equal(r.spin,0);assert.equal(r.features.sampleCount,0);
});
test('power rises smoothly without hitting max for normal motion',()=>{
 const slow=estimateThrow([sample(980,3)],1000,0,0);
 const medium=estimateThrow([sample(980,17)],1000,0,0);
 const fast=estimateThrow([sample(980,29)],1000,0,0);
 assert.ok(slow.power<medium.power&&medium.power<fast.power&&fast.power<.9);
});
test('old acceleration has less effect than a recent swing',()=>{
 const samples=[sample(350,20)];
 assert.ok(estimateThrow(samples,400,0,0).power>estimateThrow(samples,950,0,0).power);
});
test('right twist: measured negative alpha produces positive spin',()=>{
 const r=estimateThrow([sample(980,9,-65,185,82)],1000,25,0);
 assert.ok(r.spin>.15&&r.spin<.6);
 assert.ok(r.aim>0);
});
test('left twist: measured positive alpha produces negative spin',()=>{
 const r=estimateThrow([sample(980,9,85,199,-109)],1000,-40,0);
 assert.ok(r.spin<-.2&&r.spin>-.6);
 assert.ok(r.aim<0);
});
test('straight throw has near-zero spin regardless of beta or gamma',()=>{
 const r=estimateThrow([sample(980,9,.6,176,180)],1000,0,0);
 assert.equal(r.spin,0);
});
test('gamma steering alone does not create hook',()=>{
 const a=estimateThrow([sample(980,9,0,180,200)],1000,-60,0);
 const b=estimateThrow([sample(980,9,0,180,-200)],1000,60,0);
 assert.equal(a.spin,0);assert.equal(b.spin,0);
 assert.notEqual(a.aim,b.aim);
});
test('beta forward swing alone does not create spin',()=>{
 const r=estimateThrow([sample(980,9,0,340,0)],1000,0,0);
 assert.equal(r.spin,0);
});
test('no orientation alpha does not invent spin from gyro',()=>{
 const sample0={t:980,accel:{x:9,y:0,z:0},rotation:{alpha:300,beta:0,gamma:200},orientationRates:null};
 assert.equal(estimateThrow([sample0],1000,0,0).spin,0);
});
test('native Safari rate fields alpha beta gamma are preserved',()=>{
 const r=rotationRateVector({alpha:-65.3,beta:184.5,gamma:81.9});
 assert.deepEqual(r,{alpha:-65.3,beta:184.5,gamma:81.9});
 assert.ok(rotationMagnitude(r)>200);
});
test('missing native rotationRate is explicitly unavailable',()=>{
 assert.deepEqual(rotationRateVector(null),{alpha:null,beta:null,gamma:null});
 assert.equal(rotationMagnitude(rotationRateVector(null)),0);
});
test('three-axis diagnostic preserves signed rates',()=>{
 const s=[
  {t:900,orientationRates:{alpha:20,beta:-25,gamma:50},rotation:{alpha:8,beta:-12,gamma:26}},
  {t:930,orientationRates:{alpha:40,beta:-35,gamma:70},rotation:{alpha:16,beta:-18,gamma:30}}
 ];
 const d=summarizeAxes(s,1000);
 assert.equal(d.samples,2);
 assert.ok(d.orientationDegPerSec.alpha>0);
 assert.ok(d.orientationDegPerSec.beta<0);
 assert.ok(d.motionDegPerSec.gamma>0);
});
test('diagnostic ignores old samples and tolerates null motion axes',()=>{
 const d=summarizeAxes([
  {t:500,orientationRates:{gamma:300},rotation:{alpha:300}},
  {t:980,orientationRates:{gamma:-12},rotation:{beta:null}}
 ],1000);
 assert.equal(d.samples,1);
 assert.equal(d.orientationDegPerSec.alpha,null);
 assert.equal(d.orientationDegPerSec.gamma,-12);
 assert.equal(d.motionDegPerSec.beta,null);
});
