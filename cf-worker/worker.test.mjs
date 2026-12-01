import assert from 'node:assert/strict';
import { test } from 'node:test';
import worker from './worker.js';

const token = [123, 'test-key'].join(':');
const endpoint = 'https://relay.example.com';
const request = (route, method = 'GET') => new Request(endpoint + route, { method });

for (const [title, route, method, env, status] of [
  ['health works without credentials', '/health', 'GET', {}, 200],
  ['unconfigured relay denies requests', `/bot${token}/getMe`, 'GET', {}, 503],
  ['unlisted token is rejected', '/bot456:not-allowed/getMe', 'GET', { BOT_TOKEN: token }, 403],
  ['unlisted Bot API method is rejected', `/bot${token}/sendMessage`, 'GET', { BOT_TOKEN: token }, 403],
  ['file endpoint only accepts retrieval', `/file/bot${token}/stickers/test.webp`, 'POST', { BOT_TOKEN: token }, 405],
]) {
  test(title, async (t) => {
    const upstream = t.mock.method(globalThis, 'fetch', () => assert.fail('unexpected upstream request'));
    const response = await worker.fetch(request(route, method), env);
    assert.equal(response.status, status);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    assert.equal(upstream.mock.callCount(), 0);
  });
}

test('authorized requests use only Telegram, without redirects or caching', async (t) => {
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url.origin, 'https://api.telegram.org');
    assert.equal(url.pathname, `/bot${token}/getUpdates`);
    assert.equal(url.searchParams.get('timeout'), '25');
    assert.equal(options.redirect, 'error');
    return Response.json({ ok: true, result: [] }, { headers: { 'cache-control': 'public' } });
  });
  const response = await worker.fetch(request(`/bot${token}/getUpdates?timeout=200`), { ALLOWED_TOKENS: token });
  assert.deepEqual(await response.json(), { ok: true, result: [] });
  assert.equal(response.headers.get('cache-control'), 'no-store');
});

test('upstream failures do not echo credentials', async (t) => {
  t.mock.method(globalThis, 'fetch', async () => { throw new Error(token); });
  const response = await worker.fetch(request(`/bot${token}/getMe`), { BOT_TOKEN: token });
  assert.equal(response.status, 502);
  assert.doesNotMatch(await response.text(), /test-key/);
});
