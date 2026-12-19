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
    const tick = () => { if (!timers.has(id)) return; fn(...args); timers.set(id, tick); __native.timer(id, Math.max(1, Number(ms) || 1)); };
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
        const bytes = buf instanceof Uint8Array ? buf : new Uint8Array(buf.buffer ? buf.buffer : buf);
        const bin = bytesToBinary(bytes);
        if (this.label === 'utf-8' || this.label === 'utf8') { try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; } }
        return bin;
      }
    };
  }

  // ---------- URL / URLSearchParams (minimal) ----------
  if (typeof g.URLSearchParams === 'undefined') {
    g.URLSearchParams = class {
      constructor(init) {
        this._p = [];
        if (typeof init === 'string') {
          init.replace(/^\?/, '').split('&').filter(Boolean).forEach((kv) => {
            const i = kv.indexOf('='); const k = i < 0 ? kv : kv.slice(0, i); const v = i < 0 ? '' : kv.slice(i + 1);
            this._p.push([decodeURIComponent(k.replace(/\+/g, ' ')), decodeURIComponent(v.replace(/\+/g, ' '))]);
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
          if (p === '..') segs.pop(); else if (p !== '.' && (p !== '' || i === 0 || i === arr.length - 1)) segs.push(p);
        });
        this.pathname = segs.join('/') || '/'; if (!this.pathname.startsWith('/')) this.pathname = '/' + this.pathname;
        this.searchParams = new g.URLSearchParams(m[7] || ''); this.hash = m[8] || '';
        this.username = ''; this.password = '';
      }
      get host() { return this.hostname + (this.port ? ':' + this.port : ''); }
      get origin() { return this.protocol + '//' + this.host; }
      get search() { const q = this.searchParams.toString(); return q ? '?' + q : ''; }
      set search(v) { this.searchParams = new g.URLSearchParams(v); }
      get href() { return this.origin + this.pathname + this.search + this.hash; }
      toString() { return this.href; }
      toJSON() { return this.href; }
    };
  }

  // ---------- bridge plumbing ----------
  let reqSeq = 1;
  const pending = new Map();
  g.__pb_settle = (id, ok, payload) => {
    const p = pending.get(id); pending.delete(id);
    if (!p) return;
    if (ok) p.resolve(JSON.parse(payload)); else p.reject(new Error(payload));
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

  const fetchWithFallbacks = async (req) => {
    const raw = await nativeFetch(req);
    return (await madaraChapterFallback(req, raw)) || raw;
  };

  const b64ToBytes = (b64) => binaryToBytes(g.atob(b64 || ''));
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
        const bytes = b64ToBytes(raw.base64);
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
      .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
      .replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(parseInt(d, 10)))
      .replace(/&quot;/g, '"').replace(/&apos;|&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>')
      .replace(/&nbsp;/g, '\u00a0').replace(/&amp;/g, '&'),
    sleep: (seconds) => new Promise((r) => g.setTimeout(r, seconds * 1000)),
    registerDiscoverSection: (section, selector) => { discoverSections.push({ section, selector }); },
    unregisterDiscoverSection: (id) => { const i = discoverSections.findIndex((d) => d.section.id === id); if (i >= 0) discoverSections.splice(i, 1); },
    registeredDiscoverSections: () => discoverSections.map((d) => d.section),
    invalidateDiscoverSections: () => {},
    registerInterceptor: (id, req, res) => { interceptors.set(id, { req, res }); },
    unregisterInterceptor: (id) => { interceptors.delete(id); },
    setRedirectHandler: () => {},
    getDefaultUserAgent: async () => __native.userAgent(),
    scheduleRequest: async (request) => {
      let req = request;
      for (const it of interceptors.values()) { const f = resolveSelector(it.req); if (f) req = await f(req); }
      const raw = await fetchWithFallbacks(toNativeRequest(req));
      let buffer = b64ToBytes(raw.base64).buffer;
      const response = { url: raw.url, headers: raw.headers, status: raw.status, mimeType: raw.mimeType, cookies: [] };
      for (const it of interceptors.values()) { const f = resolveSelector(it.res); if (f) buffer = await f(req, response, buffer); }
      return [response, buffer];
    },
    arrayBufferToUTF8String: (ab) => new g.TextDecoder('utf-8').decode(new Uint8Array(ab)),
    arrayBufferToASCIIString: (ab) => bytesToBinary(new Uint8Array(ab)),
    arrayBufferToUTF16String: (ab) => String.fromCharCode.apply(null, new Uint16Array(ab)),
    base64Encode: (v) => (typeof v === 'string' ? g.btoa(unescape(encodeURIComponent(v))) : g.btoa(bytesToBinary(new Uint8Array(v)))),
    base64Decode: (v) => (typeof v === 'string' ? decodeURIComponent(escape(g.atob(v))) : binaryToBytes(g.atob(bytesToBinary(new Uint8Array(v)))).buffer),
    crypto_md5Hash: (v) => __native.md5(typeof v === 'string' ? v : bytesToBinary(new Uint8Array(v))),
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
    const m = await s.getMangaDetails(mangaId);
    api.mangaCache.set(mangaId, m);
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
      let sm = api.mangaCache.get(mangaId);
      if (!sm) { sm = await s.getMangaDetails(mangaId); api.mangaCache.set(mangaId, sm); }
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
