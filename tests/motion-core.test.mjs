import test from 'node:test';import assert from 'node:assert/strict';import {angleDifference,normalizedAim,estimateThrow} from '../motion-core.mjs';test('aim calibration',( )=>{assert.equal(normalizedAim(10,10),0);assert.equal(normalizedAim(24,10),0.2);assert.equal(angleDifference(2,358),4);});test('no samples',( )=>assert.equal(estimateThrow([],1000,0,0).power,0.025));test('stronger swing',( )=>assert.ok(estimateThrow([{t:960,accel:{x:12,y:0,z:0},rotation:{alpha:0}}],1000,0,0).power>estimateThrow([{t:960,accel:{x:1,y:0,z:0},rotation:{alpha:0}}],1000,0,0).power));

test('moderate phone tilt does not pin aim at 100 percent', () => {
  assert.equal(normalizedAim(-28, 4.6), -0.466);
  assert.ok(normalizedAim(40, 4.6) < 0.6);
});

test('spin can use orientation rate if iOS rotationRate axes are zero', () => {
  const samples = [
    {t:960,accel:{x:2,y:1,z:0},rotation:{alpha:0,beta:0,gamma:0},orientationRate:-85},
    {t:977,accel:{x:4,y:1,z:0},rotation:{alpha:0,beta:0,gamma:0},orientationRate:-120},
  ];
  const r = estimateThrow(samples, 1000, -25, 5);
  assert.ok(r.spin < -0.4 && r.spin >= -1);
  assert.ok(r.aim < 0 && r.aim > -1);
});

test('stationary phone does not invent spin', () => {
  const samples = [{t:970,accel:{x:0,y:0,z:0},rotation:{alpha:0,beta:0,gamma:0},orientationRate:0}];
  assert.equal(estimateThrow(samples,1000,0,0).spin,0);
});

test('release timing matters: old spike is discounted', () => {
  const samples=[{t:350,accel:{x:12,y:0,z:0},rotation:{alpha:0}}];
  assert.ok(estimateThrow(samples,400,0,0).power > estimateThrow(samples,950,0,0).power);
});

test('spin follows native angular rate where present', () => {
  const samples=[{t:990,accel:{x:1,y:2,z:3},rotation:{alpha:320}}];
  const r=estimateThrow(samples,1000,10,0);
  assert.ok(r.spin>0 && r.spin<=1 && r.power<=1 && r.aim<=1);
});
