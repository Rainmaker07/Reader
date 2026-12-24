// Paperback compatibility layer for JavaScriptCore.
// Implements the globals that Paperback extensions expect (0.6 `paperback-extensions-common`,
// 0.8 `@paperback/types` `App.*`, and 1.0 `Application.*`) on top of a tiny native bridge:
//   __native.fetch(id, requestJSON)      -> later __pb_settle(id, ok, payloadJSON)
//   __native.timer(id, ms)               -> later __pb_fireTimer(id)
//   __native.log(level, message)
//   __native.getState(key) / setState(key, json)
//   __native.result(callId, ok, payload)
(function (g) {
  'use strict';
  g.window = g; g.self = g; g.global = g; g.globalThis = g;
  if (typeof g.module === 'undefined') { g.module = { exports: {} }; g.exports = g.module.exports; }

  // ---------- console ----------
  const fmt = (args) => args.map((a) => {
    if (typeof a === 'string') return a;
    try { return JSON.stringify(a); } catch (e) { return String(a); }
  }).join(' ');
  g.console = {
    log: (...a) => __native.log('log', fmt(a)),
    info: (...a) => __native.log('info', fmt(a)),
    debug: (...a) => __native.log('debug', fmt(a)),
    warn: (...a) => __native.log('warn', fmt(a)),
    error: (...a) => __native.log('error', fmt(a)),
    trace: () => {}, time: () => {}, timeEnd: () => {}, assert: () => {},
  };

  // ---------- timers ----------
  let timerSeq = 1;
  const timers = new Map();
  g.setTimeout = (fn, ms, ...args) => {
    const id = timerSeq++;
    timers.set(id, () => fn(...args));
    __native.timer(id, Math.max(0, Number(ms) || 0));
    return id;
  };
  g.clearTimeout = (id) => { timers.delete(id); };
  g.setInterval = (fn, ms, ...args) => {
    const id = timerSeq++;
    // Firing takes a timer out of the list, so it is put back first; `fn` may then clear it for good.
    const tick = () => {
      timers.set(id, tick);
      try { fn(...args); } finally { if (timers.has(id)) __native.timer(id, Math.max(1, Number(ms) || 1)); }
    };
    timers.set(id, tick);
    __native.timer(id, Math.max(1, Number(ms) || 1));
    return id;
  };
  g.clearInterval = g.clearTimeout;
  g.setImmediate = (fn, ...args) => g.setTimeout(fn, 0, ...args);
  g.queueMicrotask = g.queueMicrotask || ((fn) => Promise.resolve().then(fn));
  g.__pb_fireTimer = (id) => { const fn = timers.get(id); timers.delete(id); if (fn) fn(); };

  // ---------- base64 / text ----------
  const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  g.btoa = g.btoa || function (input) {
    const str = String(input); let out = '';
    for (let i = 0; i < str.length; i += 3) {
      const a = str.charCodeAt(i), b = str.charCodeAt(i + 1), c = str.charCodeAt(i + 2);
      const n = (a << 16) | ((b || 0) << 8) | (c || 0);
      out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] + (isNaN(b) ? '=' : B64[(n >> 6) & 63]) + (isNaN(c) ? '=' : B64[n & 63]);
    }
    return out;
  };
  g.atob = g.atob || function (input) {
    const str = String(input).replace(/[^A-Za-z0-9+/]/g, ''); let out = '';
    for (let i = 0; i < str.length; i += 4) {
      const n = (B64.indexOf(str[i]) << 18) | (B64.indexOf(str[i + 1]) << 12) |
        ((B64.indexOf(str[i + 2]) & 63) << 6) | (B64.indexOf(str[i + 3]) & 63);
      out += String.fromCharCode((n >> 16) & 255);
      if (str[i + 2] !== undefined && str[i + 2] !== '=') out += String.fromCharCode((n >> 8) & 255);
      if (str[i + 3] !== undefined && str[i + 3] !== '=') out += String.fromCharCode(n & 255);
    }
    return out;
  };
  // The native versions are far quicker: without a JIT, going through a page byte by byte in JavaScript is slow.
  if (typeof __native.atob === 'function') {
    const slowBtoa = g.btoa, slowAtob = g.atob;
    g.btoa = (input) => { const v = __native.btoa(String(input)); return v == null ? slowBtoa(input) : v; };
    g.atob = (input) => { const v = __native.atob(String(input).replace(/[^A-Za-z0-9+/]/g, '')); return v == null ? slowAtob(input) : v; };
  }
  const decodeUTF8 = (bytes) => {
    if (typeof __native.utf8 === 'function' && bytes.buffer instanceof ArrayBuffer) return __native.utf8(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const bin = bytesToBinary(bytes);
    try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
  };
  // Text as its UTF-8 bytes, one character per byte.
  const utf8Binary = (s) => { try { return unescape(encodeURIComponent(s)); } catch (e) { return s; } };
  // A number that isn't a character stays as it was written.
  const codePoint = (n, text) => (n <= 0x10ffff ? String.fromCodePoint(n) : text);
  const bytesToBinary = (bytes) => { let s = ''; for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000)); return s; };
  const binaryToBytes = (s) => { const b = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) b[i] = s.charCodeAt(i) & 255; return b; };
  if (typeof g.TextEncoder === 'undefined') {
    g.TextEncoder = class { encode(s) { return binaryToBytes(unescape(encodeURIComponent(String(s)))); } };
  }
  if (typeof g.TextDecoder === 'undefined') {
    g.TextDecoder = class {
      constructor(label) { this.label = (label || 'utf-8').toLowerCase(); }
      decode(buf) {
        if (!buf) return '';
        const bytes = buf instanceof Uint8Array ? buf
          : ArrayBuffer.isView(buf) ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength) : new Uint8Array(buf);
        return this.label === 'utf-8' || this.label === 'utf8' ? decodeUTF8(bytes) : bytesToBinary(bytes);
      }
    };
  }

  // ---------- URL / URLSearchParams (minimal) ----------
  if (typeof g.URLSearchParams === 'undefined') {
    // Browsers leave text that isn't valid percent-encoding as it is.
    const decodePart = (s) => { const t = s.replace(/\+/g, ' '); try { return decodeURIComponent(t); } catch (e) { return t; } };
    g.URLSearchParams = class {
      constructor(init) {
        this._p = [];
        if (typeof init === 'string') {
          init.replace(/^\?/, '').split('&').filter(Boolean).forEach((kv) => {
            const i = kv.indexOf('='); const k = i < 0 ? kv : kv.slice(0, i); const v = i < 0 ? '' : kv.slice(i + 1);
            this._p.push([decodePart(k), decodePart(v)]);
          });
        } else if (Array.isArray(init)) { init.forEach(([k, v]) => this._p.push([String(k), String(v)])); }
        else if (init && typeof init === 'object') { Object.keys(init).forEach((k) => this._p.push([k, String(init[k])])); }
      }
      append(k, v) { this._p.push([String(k), String(v)]); }
      set(k, v) { this.delete(k); this.append(k, v); }
      get(k) { const f = this._p.find((p) => p[0] === k); return f ? f[1] : null; }
      getAll(k) { return this._p.filter((p) => p[0] === k).map((p) => p[1]); }
      has(k) { return this._p.some((p) => p[0] === k); }
      delete(k) { this._p = this._p.filter((p) => p[0] !== k); }
      forEach(cb) { this._p.forEach(([k, v]) => cb(v, k, this)); }
      entries() { return this._p[Symbol.iterator](); }
      keys() { return this._p.map((p) => p[0])[Symbol.iterator](); }
      values() { return this._p.map((p) => p[1])[Symbol.iterator](); }
      [Symbol.iterator]() { return this.entries(); }
      toString() { return this._p.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&'); }
    };
  }
  if (typeof g.URL === 'undefined') {
    const re = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/([^/?#@]*@)?([^/?#:]*)(:\d+)?)?([^?#]*)(\?[^#]*)?(#.*)?$/;
    g.URL = class {
      constructor(url, base) {
        let s = String(url);
        if (base !== undefined && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(s)) {
          const b = new g.URL(String(base));
          if (s.startsWith('//')) s = b.protocol + s;
          else if (s.startsWith('/')) s = b.origin + s;
          else if (s.startsWith('?')) s = b.origin + b.pathname + s;
          else if (s.startsWith('#')) s = b.origin + b.pathname + b.search + s;
          else s = b.origin + b.pathname.replace(/[^/]*$/, '') + s;
        }
        const m = re.exec(s);
        if (!m || !m[1]) throw new TypeError('Invalid URL: ' + url);
        this.protocol = m[1].toLowerCase(); this.hostname = (m[4] || '').toLowerCase();
        this.port = m[5] ? m[5].slice(1) : '';
        // resolve dot segments
        const segs = []; (m[6] || '/').split('/').forEach((p, i, arr) => {
          const last = i === arr.length - 1;
          if (p === '..') { if (segs.length > 1) segs.pop(); if (last) segs.push(''); }
          else if (p === '.') { if (last) segs.push(''); }
          else segs.push(p); // empty ones too: an address can carry another one in its path
        });
        this.pathname = segs.join('/') || '/'; if (!this.pathname.startsWith('/')) this.pathname = '/' + this.pathname;
        this.search = m[7] || ''; this.hash = m[8] || '';
        this.username = ''; this.password = '';
      }
      get host() { return this.hostname + (this.port ? ':' + this.port : ''); }
      get origin() { return this.protocol + '//' + this.host; }
      // Until a parameter is changed the query stays exactly as written: some servers care how it is encoded.
      get search() {
        const q = this.searchParams.toString();
        if (q === this._query) return this._written;
        return q ? '?' + q : '';
      }
      set search(v) {
        const text = String(v).replace(/^\?/, '');
        this.searchParams = new g.URLSearchParams(text);
        this._query = this.searchParams.toString();
        this._written = text ? '?' + text.replace(/ /g, '%20') : '';
      }
      get href() { return this.origin + this.pathname + this.search + this.hash; }
      toString() { return this.href; }
      toJSON() { return this.href; }
    };
  }

  // ---------- bridge plumbing ----------
  let reqSeq = 1;
  const pending = new Map();
  // An answer's body arrives as an ArrayBuffer; its text is only made if something reads it.
  const withBody = (raw, buffer) => {
    let text;
    raw.buffer = buffer;
    Object.defineProperty(raw, 'text', { enumerable: true, get: () => (text === undefined ? (text = decodeUTF8(new Uint8Array(buffer))) : text) });
    return raw;
  };
  g.__pb_settle = (id, ok, payload, buffer) => {
    const p = pending.get(id); pending.delete(id);
    if (!p) return;
    if (ok) p.resolve(buffer ? withBody(JSON.parse(payload), buffer) : JSON.parse(payload)); else p.reject(new Error(payload));
  };
  const nativeFetch = (req) => new Promise((resolve, reject) => {
    const id = reqSeq++; pending.set(id, { resolve, reject });
    __native.fetch(id, JSON.stringify(req));
  });

  // WordPress "Madara" sites: many have closed the old admin-ajax `manga_get_chapters` action, which
  // answers HTTP 400 with the body "0". The site still lists chapters at `<manga page>/ajax/chapters/`
  // (or in the manga page itself), and the extension's own parser reads that HTML just the same.
  const madaraChapterFallback = async (req, raw) => {
    try {
      if (raw.status !== 400 || String(raw.text).trim() !== '0') return null;
      if (String(req.method).toUpperCase() !== 'POST' || !/\/wp-admin\/admin-ajax\.php/.test(req.url)) return null;
      const m = /(?:^|&)action=manga_get_chapters(?:&|$)/.test(req.body || '') && /(?:^|&)manga=(\d+)/.exec(req.body || '');
      if (!m) return null;
      const origin = req.url.replace(/\/wp-admin\/.*$/, '');
      const base = Object.assign({}, req.headers || {});
      Object.keys(base).forEach((k) => { if (k.toLowerCase() === 'content-type') delete base[k]; });
      // `/?p=<id>` redirects to the manga's real page, which tells us its address.
      const page = await nativeFetch({ url: origin + '/?p=' + m[1], method: 'GET', headers: base });
      if (page.status < 200 || page.status >= 300 || !page.url || page.url.indexOf('?p=') >= 0) return null;
      const pageUrl = page.url.replace(/[?#].*$/, '').replace(/\/?$/, '/');
      const ajax = await nativeFetch({
        url: pageUrl + 'ajax/chapters/', method: 'POST',
        headers: Object.assign({}, base, { 'X-Requested-With': 'XMLHttpRequest', 'Content-Type': 'application/x-www-form-urlencoded' }),
        body: '',
      });
      const looksRight = (r) => r.status >= 200 && r.status < 300 && /wp-manga-chapter|chapter/i.test(r.text || '');
      if (looksRight(ajax)) return ajax;
      return looksRight(page) ? page : null; // some sites list the chapters right in the manga page
    } catch (e) { return null; }
  };

  // Some Madara sites answer 404 for the first listing page spelled `/page/1/` (the plain address works).
  const madaraFirstPageFallback = async (req, raw) => {
    try {
      if (raw.status !== 404 || String(req.method || 'GET').toUpperCase() !== 'GET') return null;
      const m = /^(https?:\/\/[^/?#]+)(\/(?:[^/?#]+\/)*?)page\/1\/?(\?[^#]*)?$/.exec(req.url);
      if (!m) return null;
      const retry = await nativeFetch(Object.assign({}, req, { url: m[1] + m[2] + (m[3] || '') }));
      return retry.status >= 200 && retry.status < 300 ? retry : null;
    } catch (e) { return null; }
  };

  // Some Madara sites have closed `/?s=<text>&post_type=wp-manga` (HTTP 410/404) and search at
  // `/search/<token>/<text>/` instead, where the token is written into the site's own pages.
  const searchTokens = new Map();
  const madaraSearchFallback = async (req, raw) => {
    try {
      if (![404, 410].includes(raw.status) || String(req.method || 'GET').toUpperCase() !== 'GET') return null;
      const m = /^(https?:\/\/[^/?#]+)(?:\/page\/(\d+)\/?)?\/?\?([^#]*)$/.exec(req.url);
      if (!m || !/(?:^|&)post_type=wp-manga(?:&|$)/.test(m[3])) return null;
      const q = /(?:^|&)s=([^&]*)/.exec(m[3]);
      if (!q) return null;
      const origin = m[1];
      const headers = Object.assign({}, req.headers || {});
      if (!searchTokens.has(origin)) {
        const home = await nativeFetch({ url: origin + '/', method: 'GET', headers });
        const find = (text) => /\/search\/([A-Za-z0-9_-]{4,32})\//.exec(text || '');
        let t = find(home.text);
        if (!t) {
          // The address may be built by one of the site's own scripts: look in the first few.
          const scripts = [];
          String(home.text || '').replace(/<script[^>]+src=["']([^"']+)["']/gi, (_, src) => { scripts.push(src); return ''; });
          const own = scripts.map((src) => (src.startsWith('//') ? 'https:' + src : src.startsWith('/') ? origin + src : src))
            .filter((src) => src.indexOf(origin) === 0 && !/jquery|wp-includes|wp-emoji/i.test(src)).slice(0, 6);
          for (const src of own) {
            const js = await nativeFetch({ url: src, method: 'GET', headers });
            t = find(js.text);
            if (t) break;
          }
        }
        searchTokens.set(origin, t ? t[1] : null);
      }
      const token = searchTokens.get(origin);
      if (!token) return null;
      const page = m[2] && m[2] !== '1' ? 'page/' + m[2] + '/' : '';
      const retry = await nativeFetch(Object.assign({}, req, { url: origin + '/search/' + token + '/' + q[1] + '/' + page }));
      return retry.status >= 200 && retry.status < 300 ? retry : null;
    } catch (e) { return null; }
  };

  // Some sites answer 404 for an address without the closing slash (WordPress normally redirects to it).
  const madaraSlashFallback = async (req, raw) => {
    try {
      if (raw.status !== 404 || String(req.method || 'GET').toUpperCase() !== 'GET') return null;
      const m = /^(https?:\/\/[^/?#]+(?:\/[^/?#.]+)+)(\?[^#]*)?$/.exec(req.url);
      if (!m) return null;
      const retry = await nativeFetch(Object.assign({}, req, { url: m[1] + '/' + (m[2] || '') }));
      return retry.status >= 200 && retry.status < 300 ? retry : null;
    } catch (e) { return null; }
  };

  // Some Madara sites don't serve titles at `/<folder>/<name>/`, the address extensions build, but do open them by
  // number (`/?p=<id>`). The number is known when the extension uses post ids (it saves name -> id); from that page
  // we read the chapter list, and the links in it are the real chapter addresses.
  const ok = (r) => !!r && r.status >= 200 && r.status < 300;
  const listsChapters = (r) => ok(r) && /wp-manga-chapter/i.test(r.text || '');
  const lastPart = (url) => { const parts = String(url).replace(/[?#].*$/, '').split('/').filter(Boolean); return parts[parts.length - 1] || ''; };
  const samePart = (a, b) => { try { return decodeURIComponent(a) === decodeURIComponent(b); } catch (e) { return a === b; } };
  const madaraTitleFallback = async (req, raw) => {
    try {
      if (raw.status !== 404) return null;
      const m = /^(https?:\/\/[^/?#]+)\/([^/?#]+)\/([^/?#]+)((?:\/[^/?#]+)*)\/?(\?[^#]*)?$/.exec(req.url);
      if (!m || m[2] === 'page' || m[3] === 'page') return null;
      const origin = m[1], name = m[3], rest = m[4];
      const id = Number(g.Application && g.Application.getState ? g.Application.getState(name) : NaN);
      if (!(id > 0)) return null;
      const chapter = rest && rest !== '/ajax/chapters' ? lastPart(rest) : null;
      if (chapter && String(req.method || 'GET').toUpperCase() !== 'GET') return null;
      const headers = Object.assign({}, req.headers || {});
      Object.keys(headers).forEach((k) => { if (k.toLowerCase() === 'content-type') delete headers[k]; });
      const page = await nativeFetch({ url: origin + '/?p=' + id, method: 'GET', headers });
      if (!ok(page)) return null;
      // Where the site itself says the title lives.
      const said = page.url && page.url.indexOf('?p=') < 0 ? page.url
        : (/<link[^>]+rel=["']canonical["'][^>]+href=["']([^"']+)/i.exec(page.text) || /<meta[^>]+property=["']og:url["'][^>]+content=["']([^"']+)/i.exec(page.text) || [])[1];
      const address = said && said.indexOf(origin) === 0 && said.indexOf('?') < 0 ? said.replace(/\/?$/, '/') : null;
      let list = listsChapters(page) ? page : null;
      if (!list) {
        const post = Object.assign({}, headers, { 'X-Requested-With': 'XMLHttpRequest', 'Content-Type': 'application/x-www-form-urlencoded' });
        if (address) list = await nativeFetch({ url: address + 'ajax/chapters/', method: 'POST', headers: post, body: '' });
        if (!listsChapters(list)) {
          list = await nativeFetch({ url: origin + '/wp-admin/admin-ajax.php', method: 'POST', headers: post, body: 'action=manga_get_chapters&manga=' + id });
        }
        if (!listsChapters(list)) list = null;
      }
      if (!chapter) return list;
      let target = null;
      String(list ? list.text : '').replace(/href=["']([^"'#]+)["']/gi, (_, href) => {
        if (!target && samePart(lastPart(href), chapter)) target = href.replace(/&amp;/g, '&');
        return '';
      });
      if (!target && address) target = address + chapter + '/';
      if (!target) return null;
      if (target[0] === '/') target = target[1] === '/' ? 'https:' + target : origin + target;
      if (target.indexOf(origin + '/') !== 0) return null;
      const query = m[5] ? (target.indexOf('?') < 0 ? m[5] : '&' + m[5].slice(1)) : '';
      const answer = await nativeFetch(Object.assign({}, req, { url: target + query }));
      return ok(answer) ? answer : null;
    } catch (e) { return null; }
  };

  const fetchWithFallbacks = async (req) => {
    const raw = await nativeFetch(req);
    return (await madaraChapterFallback(req, raw)) || (await madaraFirstPageFallback(req, raw))
      || (await madaraSlashFallback(req, raw)) || (await madaraTitleFallback(req, raw)) || (await madaraSearchFallback(req, raw)) || raw;
  };

  const b64ToBytes = (b64) => binaryToBytes(g.atob(b64 || ''));
  const bodyBytes = (raw) => (raw.buffer ? new Uint8Array(raw.buffer) : b64ToBytes(raw.base64));
  const makeRawData = (bytes) => {
    const raw = bytes;
    raw.toString = function () { return new g.TextDecoder('utf-8').decode(bytes); };
    return raw;
  };

  // Body encoding shared by both API generations.
  const encodeBody = (headers, data) => {
    if (data === undefined || data === null) return { body: null };
    if (typeof data === 'string') return { body: data };
    if (data instanceof ArrayBuffer || ArrayBuffer.isView(data)) {
      const bytes = data instanceof ArrayBuffer ? new Uint8Array(data) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      return { bodyBase64: g.btoa(bytesToBinary(bytes)) };
    }
    const ct = Object.keys(headers || {}).find((k) => k.toLowerCase() === 'content-type');
    const type = ct ? String(headers[ct]).toLowerCase() : '';
    // URLSearchParams is a form body, not a plain object (its keys are internal fields).
    if (typeof g.URLSearchParams === 'function' && data instanceof g.URLSearchParams) {
      return { body: data.toString(), contentType: ct ? undefined : 'application/x-www-form-urlencoded' };
    }
    if (type.includes('x-www-form-urlencoded')) {
      return { body: Object.keys(data).map((k) => encodeURIComponent(k) + '=' + encodeURIComponent(data[k])).join('&') };
    }
    return { body: JSON.stringify(data), contentType: ct ? undefined : 'application/json' };
  };

  const cookieHeader = (cookies) => {
    if (!cookies) return undefined;
    if (Array.isArray(cookies)) return cookies.map((c) => c.name + '=' + c.value).join('; ') || undefined;
    const keys = Object.keys(cookies); return keys.length ? keys.map((k) => k + '=' + cookies[k]).join('; ') : undefined;
  };

  const toNativeRequest = (req) => {
    const headers = Object.assign({}, req.headers || {});
    const enc = encodeBody(headers, req.data !== undefined ? req.data : req.body);
    if (enc.contentType) headers['Content-Type'] = enc.contentType;
    const cookie = cookieHeader(req.cookies);
    if (cookie && !headers.Cookie && !headers.cookie) headers.Cookie = cookie;
    let url = String(req.url) + (req.param || '');
    return { url, method: (req.method || 'GET').toUpperCase(), headers, body: enc.body, bodyBase64: enc.bodyBase64 };
  };

  // ---------- state ----------
  const getState = (key) => { const v = __native.getState(String(key)); return v == null || v === '' ? undefined : JSON.parse(v); };
  const setState = (key, value) => { __native.setState(String(key), value === undefined ? '' : JSON.stringify(value)); };

  // ---------- Paperback 0.8 `App` namespace ----------
  const identity = (info) => Object.assign({}, info || {});
  const AppBase = {
    createRequest: (info) => Object.assign({ method: 'GET', headers: {}, cookies: [] }, info),
    createRequestManager: (info) => {
      const mgr = Object.assign({ requestsPerSecond: 2.5, requestTimeout: 20000 }, info || {});
      mgr.getDefaultUserAgent = async () => __native.userAgent();
      mgr.cookieStore = mgr.cookieStore || { getAllCookies: () => [], addCookie: () => {}, removeCookie: () => {} };
      mgr.schedule = async (request, retry) => {
        let req = request;
        if (mgr.interceptor && mgr.interceptor.interceptRequest) req = await mgr.interceptor.interceptRequest(req);
        const raw = await fetchWithFallbacks(toNativeRequest(req));
        const bytes = bodyBytes(raw);
        let response = { data: raw.text, rawData: makeRawData(bytes), status: raw.status, headers: raw.headers, request: req, url: raw.url };
        if (mgr.interceptor && mgr.interceptor.interceptResponse) response = await mgr.interceptor.interceptResponse(response);
        return response;
      };
      return mgr;
    },
    createSourceStateManager: () => ({
      store: async (k, v) => setState(k, v),
      retrieve: async (k) => getState(k),
      keychain: { store: async (k, v) => setState('secure.' + k, v), retrieve: async (k) => getState('secure.' + k) },
    }),
    createSecureStateManager: () => ({ store: async (k, v) => setState('secure.' + k, v), retrieve: async (k) => getState('secure.' + k) }),
    createRawData: (info) => makeRawData(info && info.byteArray ? Uint8Array.from(info.byteArray) : new Uint8Array(0)),
    createChapter: (info) => Object.assign({ volume: 0, name: '', group: '', langCode: 'en', time: new Date(), sortingIndex: 0 }, info),
    createMangaInfo: (info) => Object.assign({ artist: '', author: '', hentai: false, tags: [], covers: [] }, info),
    createPagedResults: (info) => Object.assign({ results: [] }, info),
    createDUIBinding: (info) => info,
  };
  // 0.8 settings menus are built from `createDUI…` calls; tag each one so the native screen knows what it is.
  const duiTypes = {
    createDUISection: 'section', createDUISwitch: 'switch', createDUISelect: 'select', createDUIInputField: 'input',
    createDUISecureInputField: 'secure', createDUIStepper: 'stepper', createDUILabel: 'label',
    createDUIMultilineLabel: 'label', createDUIButton: 'button', createDUINavigationButton: 'nav',
    createDUIForm: 'form', createDUILink: 'link', createDUIOAuthButton: 'label',
  };
  Object.keys(duiTypes).forEach((name) => {
    const make = (info) => Object.assign({}, info, { __dui: duiTypes[name] });
    AppBase[name] = make;
    if (typeof g[name] === 'undefined') g[name] = make; // 0.6 extensions call these as globals
  });
  g.App = new Proxy(AppBase, {
    get: (t, k) => (k in t ? t[k] : (typeof k === 'string' && k.startsWith('create') ? identity : undefined)),
  });

  // ---------- Paperback 0.6 globals ----------
  const legacy = {
    createRequestObject: AppBase.createRequest,
    createRequestManager: AppBase.createRequestManager,
    createSourceStateManager: AppBase.createSourceStateManager,
    createPagedResults: AppBase.createPagedResults,
    createChapter: AppBase.createChapter,
    createCookie: identity, createManga: identity, createChapterDetails: identity, createMangaTile: identity,
    createIconText: identity, createHomeSection: identity, createTag: identity, createTagSection: identity,
    createSearchRequest: identity, createSection: identity, createButton: identity, createNavigationButton: identity,
    createSelect: identity, createSwitch: identity, createInputField: identity, createLabel: identity,
    createHeader: identity, createMultilineLabel: identity, createOAuthButton: identity, createSecureInputField: identity,
    createStepper: identity, createForm: identity, createRawData: AppBase.createRawData,
  };
  Object.keys(legacy).forEach((k) => { if (typeof g[k] === 'undefined') g[k] = legacy[k]; });

  // ---------- Paperback 1.0 `Application` namespace ----------
  const selectors = new Map();
  const interceptors = new Map();
  const discoverSections = [];
  const resolveSelector = (s) => (typeof s === 'function' ? s : selectors.get(s));
  g.Application = {
    isResourceLimited: false, filterAdultTitles: false, filterMatureTitles: false,
    decodeHTMLEntities: (str) => String(str)
      .replace(/&#x([0-9a-f]+);/gi, (all, h) => codePoint(parseInt(h, 16), all))
      .replace(/&#(\d+);/g, (all, d) => codePoint(parseInt(d, 10), all))
      .replace(/&quot;/g, '"').replace(/&apos;|&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>')
      .replace(/&nbsp;/g, '\u00a0').replace(/&amp;/g, '&'),
    sleep: (seconds) => new Promise((r) => g.setTimeout(r, seconds * 1000)),
    registerDiscoverSection: (section, selector) => { discoverSections.push({ section, selector }); },
    unregisterDiscoverSection: (id) => { const i = discoverSections.findIndex((d) => d.section.id === id); if (i >= 0) discoverSections.splice(i, 1); },
    registeredDiscoverSections: () => discoverSections.map((d) => d.section),
    invalidateDiscoverSections: () => {},
    formDidChange: () => {}, // the native settings screen reloads itself after every change
    registerInterceptor: (id, req, res) => { interceptors.set(id, { req, res }); },
    unregisterInterceptor: (id) => { interceptors.delete(id); },
    setRedirectHandler: () => {},
    getDefaultUserAgent: async () => __native.userAgent(),
    scheduleRequest: async (request) => {
      let req = request;
      for (const it of interceptors.values()) { const f = resolveSelector(it.req); if (f) req = await f(req); }
      const raw = await fetchWithFallbacks(toNativeRequest(req));
      let buffer = bodyBytes(raw).buffer;
      const response = { url: raw.url, headers: raw.headers, status: raw.status, mimeType: raw.mimeType, cookies: [] };
      for (const it of interceptors.values()) { const f = resolveSelector(it.res); if (f) buffer = await f(req, response, buffer); }
      return [response, buffer];
    },
    arrayBufferToUTF8String: (ab) => new g.TextDecoder('utf-8').decode(new Uint8Array(ab)),
    arrayBufferToASCIIString: (ab) => bytesToBinary(new Uint8Array(ab)),
    arrayBufferToUTF16String: (ab) => String.fromCharCode.apply(null, new Uint16Array(ab)),
    base64Encode: (v) => (typeof v === 'string' ? g.btoa(unescape(encodeURIComponent(v))) : g.btoa(bytesToBinary(new Uint8Array(v)))),
    base64Decode: (v) => (typeof v === 'string' ? decodeURIComponent(escape(g.atob(v))) : binaryToBytes(g.atob(bytesToBinary(new Uint8Array(v)))).buffer),
    crypto_md5Hash: (v) => __native.md5(typeof v === 'string' ? utf8Binary(v) : bytesToBinary(new Uint8Array(v))),
    getSecureState: (k) => getState('secure.' + k),
    setSecureState: (v, k) => setState('secure.' + k, v),
    getState: (k) => getState(k),
    setState: (v, k) => setState(k, v),
    resetAllState: () => __native.resetState(),
    executeInWebView: async () => { throw new Error('executeInWebView is not supported yet'); },
    SelectorRegistry: {
      registerSelector: (id, obj, key) => selectors.set(id, obj[key].bind(obj)),
      unregisterSelector: (id) => selectors.delete(id),
      selector: (id) => resolveSelector(id),
    },
    Selector: (obj, key) => { const f = obj[key]; return typeof f === 'function' ? f.bind(obj) : f; },
  };

  // ---------- host-facing API: normalises every API generation ----------
  const api = { source: null, info: null, generation: 0, mangaCache: new Map(), chapterCache: new Map() };

  const textOf = (v) => (v && typeof v === 'object' ? (v.text !== undefined ? v.text : '') : (v === undefined || v === null ? '' : String(v)));
  const ms = (d) => { if (d === undefined || d === null || d === '') return null; const t = +new Date(d); return isNaN(t) ? null : t; };

  api.load = function (sourceId) {
    const containers = [g.Sources, g._Sources, g.source, g.module && g.module.exports, g.exports, g].filter(Boolean);
    let entry = null, info = null;
    for (const c of containers) {
      if (!entry && c[sourceId]) entry = c[sourceId];
      if (!info && c[sourceId + 'Info']) info = c[sourceId + 'Info'];
    }
    if (!entry) {
      for (const c of containers) {
        for (const k of Object.keys(c)) {
          const v = c[k];
          if (v && (typeof v === 'function' ? v.prototype && v.prototype.getMangaDetails : typeof v.getMangaDetails === 'function')) { entry = v; break; }
        }
        if (entry) break;
      }
    }
    if (!entry) throw new Error('Extension bundle did not export source "' + sourceId + '"');
    api.source = typeof entry === 'function' ? new entry(g.cheerio) : entry;
    api.info = info;
    // 1.0 sources take a SourceManga in getChapters and expose initialise().
    api.generation = typeof api.source.initialise === 'function' ? 10 : 8;
    return { generation: api.generation, name: info && info.name, version: info && info.version };
  };

  api.initialise = async function () {
    if (api.generation === 10) await api.source.initialise();
  };

  // Opening a title asks for its details and its chapters at the same time, and 1.0 sources need the details for
  // both. Whoever comes second waits for the first one's answer instead of loading the page again.
  const detailsRunning = new Map();
  const loadDetails = (mangaId) => {
    const running = detailsRunning.get(mangaId);
    if (running) return running;
    const p = Promise.resolve().then(() => api.source.getMangaDetails(mangaId))
      .then((m) => { api.mangaCache.set(mangaId, m); return m; });
    detailsRunning.set(mangaId, p);
    const done = () => { detailsRunning.delete(mangaId); };
    p.then(done, done);
    return p;
  };

  const mapTile = (t) => ({
    id: String(t.mangaId !== undefined ? t.mangaId : t.id),
    title: textOf(t.title), image: t.imageUrl || t.image || '', subtitle: textOf(t.subtitle || t.subtitleText),
  });

  api.search = async function (query, metadata) {
    const s = api.source;
    if (api.generation === 10) {
      if (!query) {
        const sections = (s.getDiscoverSections ? await s.getDiscoverSections() : []) || [];
        const section = sections.find((x) => x.type !== 'genres' && x.type !== 2) || sections[0];
        if (section && s.getDiscoverSectionItems) {
          const r = await s.getDiscoverSectionItems(section, metadata || undefined);
          const items = (r.items || []).filter((i) => i.mangaId);
          return { items: items.map(mapTile), metadata: r.metadata === undefined ? null : r.metadata };
        }
      }
      const r = await s.getSearchResults({ title: query || '' }, metadata || undefined, undefined);
      return { items: (r.items || []).map(mapTile), metadata: r.metadata === undefined ? null : r.metadata };
    }
    if (!query && s.getHomePageSections && !metadata) {
      const sections = [];
      await s.getHomePageSections((section) => { const i = sections.findIndex((x) => x.id === section.id); if (i >= 0) sections[i] = section; else sections.push(section); });
      const section = sections.find((x) => (x.items || []).length) || sections[0];
      if (section) {
        return { items: (section.items || []).map(mapTile), metadata: section.containsMoreItems && s.getViewMoreItems ? { __viewMore: section.id } : null };
      }
    }
    if (metadata && metadata.__viewMore) {
      const r = await s.getViewMoreItems(metadata.__viewMore, metadata.inner);
      return { items: (r.results || []).map(mapTile), metadata: r.metadata ? { __viewMore: metadata.__viewMore, inner: r.metadata } : null };
    }
    const request = { title: query || '', includedTags: [], excludedTags: [], parameters: {}, includeOperator: 'AND', excludeOperator: 'OR' };
    const r = await (s.getSearchResults || s.searchRequest).call(s, request, metadata || undefined);
    return { items: (r.results || []).map(mapTile), metadata: r.metadata === undefined ? null : r.metadata };
  };

  const statusText = (st) => {
    if (typeof st === 'number') return ['completed', 'ongoing', 'unknown', 'abandoned', 'hiatus'][st] || 'unknown';
    return st ? String(st) : '';
  };

  api.details = async function (mangaId) {
    const s = api.source;
    const m = await loadDetails(mangaId);
    if (api.generation === 10) {
      const i = m.mangaInfo || {};
      return {
        title: i.primaryTitle || '', image: i.thumbnailUrl || '', desc: i.synopsis || '', status: statusText(i.status),
        author: i.author || '', artist: i.artist || '',
        tags: (i.tagGroups || []).flatMap((g2) => (g2.tags || []).map((t) => t.title || t.label || t.id)),
        nsfw: i.contentRating === 'ADULT', url: i.shareUrl || '', webtoon: !!i.isWebtoon,
      };
    }
    const i = m.mangaInfo || m; // 0.8 SourceManga or 0.6 Manga
    const share = s.getMangaShareUrl ? s.getMangaShareUrl(mangaId) : '';
    return {
      title: (i.titles && i.titles[0]) || '', image: i.image || '', desc: i.desc || '', status: statusText(i.status),
      author: i.author || '', artist: i.artist || '',
      tags: (i.tags || []).flatMap((sec) => (sec.tags || []).map((t) => t.label || t.id)),
      nsfw: !!i.hentai, url: share || '', webtoon: false,
    };
  };

  api.chapters = async function (mangaId) {
    const s = api.source;
    let list;
    if (api.generation === 10) {
      const sm = detailsRunning.has(mangaId) || !api.mangaCache.has(mangaId) ? await loadDetails(mangaId) : api.mangaCache.get(mangaId);
      list = await s.getChapters(sm);
      list.forEach((c) => api.chapterCache.set(mangaId + '|' + c.chapterId, c));
      return list.map((c) => ({
        id: String(c.chapterId), number: c.chapNum, volume: c.volume || null, title: c.title || '',
        date: ms(c.publishDate || c.creationDate), group: c.version || '', lang: c.langCode || '', sortingIndex: c.sortingIndex === undefined ? null : c.sortingIndex,
      }));
    }
    list = await s.getChapters(mangaId);
    return list.map((c) => ({
      id: String(c.id), number: c.chapNum, volume: c.volume || null, title: c.name || '',
      date: ms(c.time), group: c.group || '', lang: c.langCode || '', sortingIndex: c.sortingIndex === undefined ? null : c.sortingIndex,
    }));
  };

  api.pages = async function (mangaId, chapterId) {
    const s = api.source;
    let details;
    if (api.generation === 10) {
      let chapter = api.chapterCache.get(mangaId + '|' + chapterId);
      if (!chapter) { await api.chapters(mangaId); chapter = api.chapterCache.get(mangaId + '|' + chapterId); }
      if (!chapter) throw new Error('Chapter not found');
      details = await s.getChapterDetails(chapter);
      if (details.type === 'html') return { pages: [], html: details.html };
    } else {
      details = await s.getChapterDetails(mangaId, chapterId);
    }
    return { pages: (details.pages || []).map(String) };
  };

  api.imageHeaders = async function (url) {
    let req = { url, method: 'GET', headers: {}, cookies: [] };
    const s = api.source;
    if (api.generation === 10) {
      for (const it of interceptors.values()) { const f = resolveSelector(it.req); if (f) req = await f(req); }
    } else if (s.requestManager && s.requestManager.interceptor && s.requestManager.interceptor.interceptRequest) {
      req = await s.requestManager.interceptor.interceptRequest(req);
    }
    const headers = Object.assign({}, req.headers || {});
    const cookie = cookieHeader(req.cookies);
    if (cookie) headers.Cookie = cookie;
    return headers;
  };

  // Cloudflare hooks: the source may name the page to open, and may want the cookies afterwards.
  api.cloudflare = async function () {
    const s = api.source;
    const fn = s.getCloudflareBypassRequestAsync || s.getCloudflareBypassRequest;
    if (typeof fn !== 'function') return null;
    const req = await fn.call(s);
    if (!req || !req.url) return null;
    return { url: String(req.url), headers: req.headers || {} };
  };

  api.saveCookies = async function (cookies) {
    const s = api.source;
    if (typeof s.saveCloudflareBypassCookies === 'function') await s.saveCloudflareBypassCookies(cookies);
    return true;
  };

  // ---------- settings screens ----------
  // Both API generations describe settings as nested sections of rows (1.0 `getSettingsForm`, 0.8
  // `getSourceMenu`). Flatten either into one JSON shape for the native screen. Callbacks stay here under
  // short references; live form objects stay too, so a nested form keeps its state while it is edited.
  const forms = new Map();
  const actions = new Map();
  let refSeq = 1;
  const newRef = (fn) => { const r = 'r' + refSeq++; actions.set(r, fn); return r; };
  const str = (v) => (v === undefined || v === null ? '' : String(v));
  const optStr = (v) => (v === undefined || v === null || v === '' ? undefined : String(v));
  const asList = (v) => (Array.isArray(v) ? v.map(String) : v === undefined || v === null || v === '' ? [] : [String(v)]);
  const num = (...vs) => { for (const v of vs) if (typeof v === 'number' && isFinite(v)) return v; return undefined; };
  const callFn = async (f, ...a) => (typeof f === 'function' ? f(...a) : undefined);

  // A nested page is only built when it is opened (some pages fetch data to fill themselves in).
  const lazyForm = (f) => { const ref = newRef(null); forms.set(ref, f); return ref; };

  // 1.0: rows are plain objects with a `type`.
  const row10 = async (row) => {
    const out = { id: str(row.id), kind: 'label', title: str(row.title), subtitle: optStr(row.subtitle) };
    switch (row.type) {
      case 'toggleRow':
        Object.assign(out, { kind: 'toggle', flag: !!row.value, ref: newRef((v) => callFn(row.onValueChange, !!v)) });
        break;
      case 'inputRow': case 'secureInputRow':
        Object.assign(out, { kind: 'text', text: str(row.value), secure: row.type === 'secureInputRow',
                             ref: newRef((v) => callFn(row.onValueChange, str(v))) });
        break;
      case 'selectRow': case 'menuRow': {
        const options = (row.options || []).map((o) => ({ id: str(o.id), title: str(o.title !== undefined ? o.title : o.id) }));
        const asArray = row.type === 'selectRow' || Array.isArray(row.value);
        const max = num(row.maxItemCount);
        Object.assign(out, { kind: 'select', options, selected: asList(row.value), multi: max !== undefined && max > 1,
                             ref: newRef((v) => callFn(row.onValueChange, asArray ? asList(v) : asList(v)[0])) });
        break;
      }
      case 'stepperRow':
        Object.assign(out, { kind: 'stepper', number: num(row.value) || 0, min: num(row.minValue, row.min),
                             max: num(row.maxValue, row.max), step: num(row.stepValue, row.step) || 1,
                             ref: newRef((v) => callFn(row.onValueChange, Number(v))) });
        break;
      case 'buttonRow':
        Object.assign(out, { kind: 'button', ref: newRef(() => callFn(row.onSelect)) });
        break;
      case 'navigationRow':
        if (row.form) Object.assign(out, { kind: 'nav', text: optStr(row.value), formRef: lazyForm(row.form) });
        else Object.assign(out, { text: optStr(row.value) });
        break;
      default: // labelRow and anything newer
        Object.assign(out, { text: optStr(row.value) });
        if (typeof row.onSelect === 'function') out.ref = newRef(() => callFn(row.onSelect));
    }
    return out;
  };

  const form10 = async (f) => {
    const ref = newRef(null);
    forms.set(ref, f);
    const raw = (await f.getSections()) || [];
    const sections = [];
    for (let i = 0; i < raw.length; i++) {
      const sec = raw[i];
      if (!sec || sec.isHidden) continue;
      const rows = [];
      for (const r of sec.items || []) { if (r && !r.isHidden) rows.push(await row10(r)); }
      sections.push({ id: str(sec.id || i), header: optStr(sec.header), footer: optStr(sec.footer), rows });
    }
    const out = { ref, title: optStr(f.title), sections };
    // Some forms collect edits and only apply them when the user confirms.
    if (f.requiresExplicitSubmission && typeof f.formDidSubmit === 'function') out.submitRef = newRef(() => f.formDidSubmit());
    return out;
  };

  // 0.8: rows carry a `__dui` tag, and values live behind get/set bindings.
  const bindGet = async (b) => { try { return b && typeof b.get === 'function' ? await b.get() : undefined; } catch (e) { return undefined; } };
  const bindSet = (b, v) => (b && typeof b.set === 'function' ? b.set(v) : undefined);
  const listOf = async (v) => (typeof v === 'function' ? await v() : v) || [];

  const row8 = async (row) => {
    const out = { id: str(row.id), kind: 'label', title: str(row.label), subtitle: undefined };
    switch (row.__dui) {
      case 'switch':
        Object.assign(out, { kind: 'toggle', flag: !!(await bindGet(row.value)), ref: newRef((v) => bindSet(row.value, !!v)) });
        break;
      case 'input': case 'secure':
        Object.assign(out, { kind: 'text', text: str(await bindGet(row.value)), secure: row.__dui === 'secure',
                             ref: newRef((v) => bindSet(row.value, str(v))) });
        break;
      case 'select': {
        const ids = (row.options || []).map(String);
        const labels = row.labels || ids;
        const options = ids.map((id, i) => ({ id, title: str(labels[i] !== undefined ? labels[i] : id) }));
        Object.assign(out, { kind: 'select', options, selected: asList(await bindGet(row.value)), multi: !!row.allowsMultiselect,
                             ref: newRef((v) => bindSet(row.value, asList(v))) });
        break;
      }
      case 'stepper':
        Object.assign(out, { kind: 'stepper', number: num(await bindGet(row.value)) || 0, min: num(row.min), max: num(row.max),
                             step: num(row.step) || 1, ref: newRef((v) => bindSet(row.value, Number(v))) });
        break;
      case 'button':
        Object.assign(out, { kind: 'button', ref: newRef(() => callFn(row.onTap)) });
        break;
      case 'nav':
        if (row.form) Object.assign(out, { kind: 'nav', formRef: lazyForm(row.form) });
        break;
      case 'link':
        Object.assign(out, { kind: 'link', url: optStr(row.value) });
        break;
      default:
        Object.assign(out, { text: optStr(typeof row.value === 'object' ? undefined : row.value) });
    }
    return out;
  };

  const section8 = async (sec, index) => {
    if (!sec || sec.isHidden) return null;
    const rows = [];
    for (const r of await listOf(sec.rows)) { if (r && !r.isHidden) rows.push(await row8(r)); }
    return { id: str(sec.id || index), header: optStr(sec.header), footer: optStr(sec.footer), rows };
  };

  const form8 = async (f) => {
    const ref = newRef(null);
    forms.set(ref, f);
    const sections = [];
    const raw = await listOf(f.sections);
    for (let i = 0; i < raw.length; i++) { const s = await section8(raw[i], i); if (s) sections.push(s); }
    return { ref, title: optStr(f.title), sections };
  };

  // Builds (or, given a reference, rebuilds) a settings screen. `fresh` forgets every earlier one.
  api.settingsForm = async function (ref, fresh) {
    const s = api.source;
    if (fresh) { forms.clear(); actions.clear(); }
    let f = ref ? forms.get(ref) : null;
    if (f) return api.generation === 10 ? form10(f) : form8(f);
    if (api.generation === 10 && typeof s.getSettingsForm === 'function') return form10(await s.getSettingsForm());
    if (api.generation !== 10 && typeof s.getSourceMenu === 'function') {
      const menu = await s.getSourceMenu();
      return form8({ title: menu && menu.header, sections: menu ? [menu] : [] });
    }
    return { sections: [] };
  };

  // Runs a row's callback: a toggle flips, a button is pressed, a form is submitted.
  api.settingsAct = async function (ref, value) {
    const fn = actions.get(ref);
    if (fn) await fn(value);
    return null;
  };

  // Entry point used by Swift: always reports through __native.result.
  g.__pb_invoke = function (callId, method, argsJSON) {
    let args;
    try { args = JSON.parse(argsJSON); } catch (e) { args = []; }
    Promise.resolve()
      .then(() => api[method].apply(null, args))
      .then((value) => __native.result(callId, true, JSON.stringify(value === undefined ? null : value)))
      .catch((err) => __native.result(callId, false, String((err && (err.message || err)) || 'Unknown error')));
  };
  g.__pb_api = api;
})(this);
