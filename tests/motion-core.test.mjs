import test from 'node:test';
import assert from 'node:assert/strict';
import {
  angleDifference,normalizedAim,estimateThrow,summarizeAxes,
  rotationRateVector,rotationMagnitude
} from '../motion-core.mjs';

const sample=(t,accel,nativeBeta=0,orientationAlpha=0,orientationBeta=180,orientationGamma=0)=>({
  t,
  accel:{x:accel,y:0,z:0},
  rotation:{alpha:125,beta:nativeBeta,gamma:0},
  orientationRates:{alpha:orientationAlpha,beta:orientationBeta,gamma:orientationGamma}
});

test('aim calibration uses gamma orientation, not wrist spin',()=>{
 assert.equal(normalizedAim(10,10),0);
 assert.equal(normalizedAim(29,10),0.2);
 assert.equal(angleDifference(2,358),4);
 assert.ok(normalizedAim(83,0)<1);
 assert.equal(normalizedAim(150,0),1);
});
test('empty sensor history gives small force and zero spin',()=>{
 const r=estimateThrow([],1000,0,0);
 assert.equal(r.power,.04);
 assert.equal(r.spin,0);
 assert.equal(r.features.sampleCount,0);
});
test('force rises smoothly, no saturation on ordinary motion',()=>{
 const slow=estimateThrow([sample(980,3)],1000,0,0);
 const middle=estimateThrow([sample(980,17)],1000,0,0);
 const fast=estimateThrow([sample(980,29)],1000,0,0);
 assert.ok(slow.power<middle.power && middle.power<fast.power && fast.power<.9);
});
test('release timing discounts older accelerometer peaks',()=>{
 const s=[sample(350,20)];
 assert.ok(estimateThrow(s,400,0,0).power>estimateThrow(s,950,0,0).power);
});
test('real user straight swing: native beta +17 means no hook',()=>{
 const r=estimateThrow([sample(980,9,17,9.6,158.4,16.3)],1000,-6,0);
 assert.equal(r.spin,0);
});
test('real user aim-only swing: native beta +13.3 means no hook',()=>{
 const r=estimateThrow([sample(980,9,13.3,-41,96.7,2.5)],1000,-5,0);
 assert.equal(r.spin,0);
});
test('real user right twist: native beta +264.8 gives positive hook',()=>{
 const r=estimateThrow([sample(980,9,264.8,-25.1,67.2,177.3)],1000,30,0);
 assert.ok(r.spin>.5&&r.spin<.8);
});
test('real user left twist: native beta -123.8 gives negative hook',()=>{
 const r=estimateThrow([sample(980,9,-123.8,92.4,211.6,-123.9)],1000,-30,0);
 assert.ok(r.spin<-.3&&r.spin>-.6);
});
test('gamma aim changes have no effect on native-beta spin',()=>{
 const a=estimateThrow([sample(980,9,17,200,200,-250)],1000,-55,0);
 const b=estimateThrow([sample(980,9,17,-200,-200,250)],1000,55,0);
 assert.equal(a.spin,0);
 assert.equal(b.spin,0);
 assert.notEqual(a.aim,b.aim);
});
test('positive orientation alpha never overrides available native beta',()=>{
 const r=estimateThrow([sample(980,9,0,280,199,-109)],1000,0,0);
 assert.equal(r.spin,0);
});
test('native beta unavailable falls back to inverse orientation alpha',()=>{
 const s=sample(980,9,null,-85,199,-109);
 const r=estimateThrow([s],1000,0,0);
 assert.ok(r.spin>.2);
});
test('absent beta and alpha produce no artificial spin',()=>{
 const s=sample(980,9,null,0,180,0);
 s.orientationRates=null;
 assert.equal(estimateThrow([s],1000,0,0).spin,0);
});
test('native rotationRate preserves alpha beta gamma fields',()=>{
 const r=rotationRateVector({alpha:172.4,beta:-123.8,gamma:-21.3});
 assert.deepEqual(r,{alpha:172.4,beta:-123.8,gamma:-21.3});
 assert.ok(rotationMagnitude(r)>200);
});
test('rotationRate absent is explicitly unavailable',()=>{
 assert.deepEqual(rotationRateVector(null),{alpha:null,beta:null,gamma:null});
 assert.equal(rotationMagnitude(rotationRateVector(null)),0);
});
test('three-axis diagnostic retains signed gyro values',()=>{
 const ss=[
  {t:900,orientationRates:{alpha:20,beta:-25,gamma:50},rotation:{alpha:8,beta:-12,gamma:26}},
  {t:930,orientationRates:{alpha:40,beta:-35,gamma:70},rotation:{alpha:16,beta:-18,gamma:30}}
 ];
 const r=summarizeAxes(ss,1000);
 assert.equal(r.samples,2);
 assert.ok(r.orientationDegPerSec.beta<0);
 assert.ok(r.motionDegPerSec.beta<0);
});
test('diagnostic excludes stale readings and ignores null axes',()=>{
 const r=summarizeAxes([
  {t:500,orientationRates:{gamma:300},rotation:{alpha:300}},
  {t:980,orientationRates:{gamma:-12},rotation:{beta:null}}
 ],1000);
 assert.equal(r.samples,1);
 assert.equal(r.orientationDegPerSec.gamma,-12);
 assert.equal(r.motionDegPerSec.beta,null);
});
