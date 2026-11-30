import test from 'node:test';
import assert from 'node:assert/strict';
import { parsePairingPayload } from '../qr-pairing.mjs';

const page = 'https://fda1111.github.io/motion-bowling-lab/?app_version=0.8';
const secret = 'TEST_TOKEN_123456789ABCDEFG';
function url(server = 'wss://demo.trycloudflare.com/ws', room = 'BOWL7K2', token = secret) {
  const u = new URL(page);
  u.searchParams.set('server', server);
  u.searchParams.set('room', room);
  u.searchParams.set('token', token);
  return u.toString();
}
test('TV QR URL pre-fills WSS, room and secret in PWA', () => {
  const got = parsePairingPayload(url(), page);
  assert.deepEqual(got, {server: 'wss://demo.trycloudflare.com/ws', room: 'BOWL7K2', token: secret});
});
test('QR from Serveo is parsed without Cloudflare-specific assumptions', () => {
  const got = parsePairingPayload(url('wss://test.serveousercontent.com/ws','bowl123'), page);
  assert.equal(got.server, 'wss://test.serveousercontent.com/ws');
  assert.equal(got.room, 'BOWL123');
});
test('QR URL with missing ws path gets /ws', () => {
  assert.equal(parsePairingPayload(url('wss://test.example'), page).server, 'wss://test.example/ws');
});
test('pairing JSON is supported as alternative to a link', () => {
  assert.equal(parsePairingPayload(JSON.stringify({
    server: 'wss://test.example/ws', room: 'room1', token: secret
  }), page).room, 'ROOM1');
});
test('external and malicious links are rejected', () => {
  assert.throws(() => parsePairingPayload(url().replace('fda1111.github.io', 'bad.example'), page));
  assert.throws(() => parsePairingPayload('javascript:alert(1)', page));
  assert.throws(() => parsePairingPayload('https://fda1111.github.io/other/?server=wss://example', page));
});
test('non-TLS servers, bad room, and missing secret are rejected', () => {
  assert.throws(() => parsePairingPayload(url('ws://test.example/ws'), page));
  assert.throws(() => parsePairingPayload(url(undefined,'NO'), page));
  assert.throws(() => parsePairingPayload(url(undefined,undefined,''), page));
});
test('invalid QR content is rejected without navigation', () => {
  assert.throws(() => parsePairingPayload('{}',page));
  assert.throws(() => parsePairingPayload('not a URL',page));
  assert.throws(() => parsePairingPayload('x'.repeat(9000),page));
});
