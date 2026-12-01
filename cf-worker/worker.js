// Optional HTTPS relay to Telegram's official Bot API. Configure bot tokens with
// Workers secrets. Requests and responses must never be logged or cached here.
const TELEGRAM = 'https://api.telegram.org';
const DEFAULT_METHODS = [
  'getMe', 'getStickerSet', 'getFile', 'getUpdates', 'getWebhookInfo',
  'deleteWebhook', 'sendSticker', 'sendPhoto', 'sendDocument',
];
const API_ROUTE = /^\/bot(\d+:[A-Za-z0-9_-]+)\/([A-Za-z][A-Za-z0-9]*)$/;
const FILE_ROUTE = /^\/file\/bot(\d+:[A-Za-z0-9_-]+)\/(.+)$/;

function json(body, status = 200) {
  return Response.json(body, { status, headers: { 'cache-control': 'no-store' } });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === 'GET' && ['/', '/health'].includes(url.pathname)) {
      return json({ ok: true, service: 'wxtg-telegram-proxy' });
    }

    const api = API_ROUTE.exec(url.pathname);
    const file = FILE_ROUTE.exec(url.pathname);
    if (!api && !file) return json({ ok: false, description: 'not found' }, 404);

    const allowedTokens = [env.BOT_TOKEN, ...(env.ALLOWED_TOKENS || '').split(',')]
      .map((value) => value?.trim()).filter(Boolean);
    if (!allowedTokens.length) {
      return json({ ok: false, description: 'proxy not configured' }, 503);
    }
    if (!allowedTokens.includes((api || file)[1])) {
      return json({ ok: false, description: 'token not allowed' }, 403);
    }

    const verbs = api ? ['GET', 'HEAD', 'POST'] : ['GET', 'HEAD'];
    if (!verbs.includes(request.method)) {
      return json({ ok: false, description: 'HTTP method not allowed' }, 405);
    }
    const method = api?.[2];
    const methods = env.ALLOWED_METHODS?.split(',').map((value) => value.trim()) || DEFAULT_METHODS;
    if (method && !methods.includes(method)) {
      return json({ ok: false, description: 'Bot API method not allowed' }, 403);
    }

    const target = new URL(TELEGRAM);
    target.pathname = url.pathname;
    target.search = url.search;
    const headers = new Headers({ accept: request.headers.get('accept') || '*/*' });
    const contentType = request.headers.get('content-type');
    if (contentType) headers.set('content-type', contentType);
    const init = {
      method: request.method,
      headers,
      redirect: 'error',
      body: request.method === 'POST' ? request.body : undefined,
    };
    if (method === 'getUpdates') {
      const asked = Number(target.searchParams.get('timeout') || 0);
      const wait = Number.isFinite(asked) ? Math.min(Math.max(Math.trunc(asked), 0), 25) : 0;
      target.searchParams.set('timeout', String(wait));
      init.signal = AbortSignal.timeout((wait + 4) * 1000);
    }
    try {
      const response = await fetch(target, init);
      const out = new Response(response.body, response);
      out.headers.set('cache-control', 'no-store');
      return out;
    } catch (error) {
      if (method === 'getUpdates' && ['AbortError', 'TimeoutError'].includes(error.name)) {
        return json({ ok: true, result: [] });
      }
      return json({ ok: false, description: 'Telegram request failed' }, 502);
    }
  },
};
