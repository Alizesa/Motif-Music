R"LXJS(
(parameters, rawScript) => {
  'use strict';
  const stringify = JSON.stringify;
  const parse = JSON.parse;
  const now = Date.now;
  const utf8 = encodeURIComponent;
  const fromUtf8 = decodeURIComponent;
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const messageLimit = 768 * 1024;
  const requestLimit = 64 * 1024;
  const allowedQualities = ['128k', '320k', 'flac', 'flac24bit'];
  const timers = new Map();
  const queued = [];
  const events = Object.freeze({ request: 'request', inited: 'inited', updateAlert: 'updateAlert' });
  const mobile = parameters.env === 'mobile';
  let timerId = 0;
  let handler;
  let capabilities;
  let updateAlertSent = false;
  let phase = 'init';
  let result;
  const active = new Map();
  let issued = 0;
  let initRequests = 0;
  const maxInFlight = 64; // Mirrored by the untrusted-frame check in LxScriptExchange.

  // Keep mobile replies compact until a script actually reads the public
  // array. After a read or assignment the mutable array is authoritative.
  const mobileBytes = new WeakMap();
  function mobileBuffer(bytes) {
    let data;
    const body = {
      type: 'Buffer',
      get data() {
        if (mobileBytes.has(body)) {
          data = Array.from(mobileBytes.get(body));
          mobileBytes.delete(body);
        }
        return data;
      },
      set data(value) {
        mobileBytes.delete(body);
        data = value;
      },
    };
    mobileBytes.set(body, bytes);
    return body;
  }

  function bufferFrom(value, encoding = 'utf8') {
    if (value?.type === 'Buffer' || ArrayBuffer.isView(value) || Array.isArray(value)) {
      return bytesFrom(value, 'buffer');
    }
    if (typeof value !== 'string' || value.length > messageLimit) throw new TypeError('Invalid buffer');
    if (encoding === 'hex') {
      if ((!mobile && value.length % 2) || /[^0-9a-f]/i.test(value)) throw new TypeError('Invalid hex');
      const bytes = new Uint8Array(Math.ceil(value.length / 2));
      for (let i = 0; i < bytes.length; ++i) bytes[i] = parseInt(value.slice(i * 2, i * 2 + 2), 16);
      return bytes;
    }
    if (encoding === 'base64') {
      const source = value.replace(/\s/g, '').replace(/=+$/, '');
      // A boxed array plus its typed copy exceeds the worker heap at 512 KiB.
      const bytes = new Uint8Array(Math.floor(source.length * 3 / 4));
      let accumulator = 0, bits = 0, written = 0;
      for (let i = 0; i < source.length; i++) {
        const digit = alphabet.indexOf(source[i]);
        if (digit < 0) throw new TypeError('Invalid base64');
        accumulator = (accumulator << 6) | digit;
        bits += 6;
        if (bits >= 8) bytes[written++] = (accumulator >> (bits -= 8)) & 255;
      }
      return bytes;
    }
    if (mobile && encoding === 'binary') throw new Error('Binary encoding is not supported for input strings');
    if (!mobile && encoding !== 'utf8' && encoding !== 'utf-8') throw new TypeError('Unsupported encoding');
    const encoded = utf8(value);
    const bytes = [];
    for (let i = 0; i < encoded.length; i++) {
      if (encoded[i] === '%') {
        bytes.push(parseInt(encoded.slice(i + 1, i + 3), 16));
        i += 2;
      } else {
        bytes.push(encoded.charCodeAt(i));
      }
    }
    if (bytes.length > messageLimit) throw new RangeError('Input too long');
    return new Uint8Array(bytes);
  }

  function bufToString(buffer, encoding = 'utf8') {
    if ((!Array.isArray(buffer) && !ArrayBuffer.isView(buffer)) ||
        !Number.isInteger(buffer.length) || buffer.length > messageLimit) throw new TypeError('Invalid buffer');
    if (mobile && encoding === 'binary') return buffer;
    if (encoding === 'base64') {
      let out = '';
      for (let i = 0; i < buffer.length; i += 3) {
        const n = ((buffer[i] & 255) << 16) | ((buffer[i + 1] & 255) << 8) | (buffer[i + 2] & 255);
        out += alphabet[n >> 18] + alphabet[(n >> 12) & 63] +
          (i + 1 < buffer.length ? alphabet[(n >> 6) & 63] : '=') +
          (i + 2 < buffer.length ? alphabet[n & 63] : '=');
      }
      return out;
    }
    let out = '';
    for (const value of buffer) {
      out += (encoding === 'hex' ? '' : '%') + (value & 255).toString(16).padStart(2, '0');
    }
    if (encoding === 'hex') return out;
    if (mobile || encoding === 'utf8' || encoding === 'utf-8') return fromUtf8(out);
    throw new TypeError('Unsupported encoding');
  }

  function bytesFrom(value, name) {
    if (typeof value === 'string') return bufferFrom(value, 'utf8');
    if (value?.type === 'Buffer') {
      const bytes = mobileBytes.get(value);
      if (bytes) return new Uint8Array(bytes);
      if (Array.isArray(value.data)) value = value.data;
    }
    if (Array.isArray(value) || (ArrayBuffer.isView(value) && Number.isInteger(value.length))) {
      if (value.length > messageLimit) throw new RangeError('Input too long');
      const out = new Uint8Array(value.length);
      for (let i = 0; i < value.length; i++) out[i] = value[i] & 255;
      return out;
    }
    throw new TypeError('Invalid ' + name);
  }

  const md5Shifts = [
    7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
    5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
    4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
    6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21,
  ];
  const md5Constants = [
    0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
    0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
    0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
    0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
    0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
    0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
    0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
    0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391,
  ];

  function md5Hex(input) {
    const paddedLength = (((input.length + 8) >>> 6) + 1) << 6;
    const bytes = new Uint8Array(paddedLength);
    bytes.set(input);
    bytes[input.length] = 128;
    const bits = input.length * 8;
    bytes[paddedLength - 8] = bits & 255;
    bytes[paddedLength - 7] = (bits >>> 8) & 255;
    bytes[paddedLength - 6] = (bits >>> 16) & 255;
    bytes[paddedLength - 5] = (bits >>> 24) & 255;
    let a = 0x67452301;
    let b = 0xefcdab89;
    let c = 0x98badcfe;
    let d = 0x10325476;
    const words = new Uint32Array(16);
    for (let offset = 0; offset < bytes.length; offset += 64) {
      for (let i = 0; i < 16; i++) {
        const at = offset + i * 4;
        words[i] = bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16) |
          (bytes[at + 3] << 24);
      }
      let x = a, y = b, z = c, w = d;
      for (let i = 0; i < 64; i++) {
        let f, g;
        if (i < 16) {
          f = (y & z) | (~y & w);
          g = i;
        } else if (i < 32) {
          f = (w & y) | (~w & z);
          g = (5 * i + 1) & 15;
        } else if (i < 48) {
          f = y ^ z ^ w;
          g = (3 * i + 5) & 15;
        } else {
          f = z ^ (y | ~w);
          g = (7 * i) & 15;
        }
        const sum = (x + f + md5Constants[i] + words[g]) | 0;
        const shift = md5Shifts[i];
        const rotated = (sum << shift) | (sum >>> (32 - shift));
        const next = (y + rotated) | 0;
        x = w;
        w = z;
        z = y;
        y = next;
      }
      a = (a + x) | 0;
      b = (b + y) | 0;
      c = (c + z) | 0;
      d = (d + w) | 0;
    }
    let out = '';
    for (const value of [a, b, c, d]) {
      for (let i = 0; i < 4; i++) out += ((value >>> (i * 8)) & 255).toString(16).padStart(2, '0');
    }
    return out;
  }

  function aesMultiply(left, right) {
    let result = 0;
    for (let i = 0; i < 8; i++) {
      if (right & 1) result ^= left;
      const high = left & 128;
      left = (left << 1) & 255;
      if (high) left ^= 27;
      right >>>= 1;
    }
    return result;
  }

  function makeAesSbox() {
    const table = new Uint8Array(256);
    for (let value = 0; value < 256; value++) {
      let inverse = 0;
      if (value) {
        inverse = 1;
        let base = value;
        for (let power = 254; power > 0; power >>>= 1) {
          if (power & 1) inverse = aesMultiply(inverse, base);
          base = aesMultiply(base, base);
        }
      }
      const rotate = shift => ((inverse << shift) | (inverse >>> (8 - shift))) & 255;
      table[value] = inverse ^ rotate(1) ^ rotate(2) ^ rotate(3) ^ rotate(4) ^ 99;
    }
    return table;
  }
  const aesSbox = makeAesSbox();

  function aesKeySchedule(key) {
    const words = key.length / 4;
    const rounds = words + 6;
    const schedule = new Uint32Array(4 * (rounds + 1));
    for (let i = 0; i < words; i++) {
      schedule[i] = (key[i * 4] << 24) | (key[i * 4 + 1] << 16) |
        (key[i * 4 + 2] << 8) | key[i * 4 + 3];
    }
    let rcon = 1;
    for (let i = words; i < schedule.length; i++) {
      let temp = schedule[i - 1];
      if (i % words === 0) {
        temp = ((temp << 8) | (temp >>> 24)) >>> 0;
        temp = (aesSbox[(temp >>> 24) & 255] << 24) |
          (aesSbox[(temp >>> 16) & 255] << 16) |
          (aesSbox[(temp >>> 8) & 255] << 8) | aesSbox[temp & 255];
        temp = (temp ^ (rcon << 24)) >>> 0;
        rcon = ((rcon << 1) ^ ((rcon & 128) ? 27 : 0)) & 255;
      } else if (words > 6 && i % words === 4) {
        temp = (aesSbox[(temp >>> 24) & 255] << 24) |
          (aesSbox[(temp >>> 16) & 255] << 16) |
          (aesSbox[(temp >>> 8) & 255] << 8) | aesSbox[temp & 255];
      }
      schedule[i] = (schedule[i - words] ^ temp) >>> 0;
    }
    return { schedule, rounds };
  }

  function aesEncryptBlock(block, key) {
    const state = Uint8Array.from(block);
    const addRoundKey = round => {
      for (let i = 0; i < 16; i++) {
        const word = key.schedule[round * 4 + (i >> 2)];
        state[i] ^= (word >>> (24 - (i & 3) * 8)) & 255;
      }
    };
    addRoundKey(0);
    for (let round = 1; round <= key.rounds; round++) {
      for (let i = 0; i < 16; i++) state[i] = aesSbox[state[i]];
      const shifted = Uint8Array.from(state);
      for (let row = 1; row < 4; row++) {
        for (let column = 0; column < 4; column++) {
          state[column * 4 + row] = shifted[((column + row) & 3) * 4 + row];
        }
      }
      if (round !== key.rounds) {
        for (let column = 0; column < 4; column++) {
          const at = column * 4;
          const a0 = state[at], a1 = state[at + 1];
          const a2 = state[at + 2], a3 = state[at + 3];
          const all = a0 ^ a1 ^ a2 ^ a3;
          const double = value => ((value << 1) ^ ((value & 128) ? 27 : 0)) & 255;
          state[at] = a0 ^ all ^ double(a0 ^ a1);
          state[at + 1] = a1 ^ all ^ double(a1 ^ a2);
          state[at + 2] = a2 ^ all ^ double(a2 ^ a3);
          state[at + 3] = a3 ^ all ^ double(a3 ^ a0);
        }
      }
      addRoundKey(round);
    }
    return state;
  }

  function aesEncrypt(buffer, mode, keyValue, ivValue) {
    if (mode !== 'aes-128-cbc' && mode !== 'aes-128-ecb') {
      throw new Error('Unsupported AES mode');
    }
    const key = bytesFrom(keyValue, 'key');
    if (key.length !== 16 && key.length !== 24 && key.length !== 32) {
      throw new RangeError('Invalid AES key length');
    }
    let input = bytesFrom(buffer, 'buffer');
    let iv = null;
    if (mode === 'aes-128-cbc') {
      const source = ivValue === '' ? new Uint8Array(0) : bytesFrom(ivValue, 'iv');
      iv = new Uint8Array(16);
      iv.set(source.subarray(0, 16));
      const padding = 16 - (input.length % 16);
      const padded = new Uint8Array(input.length + padding);
      padded.set(input);
      padded.fill(padding, input.length);
      input = padded;
    } else if (input.length % 16 !== 0) {
      throw new RangeError('AES-ECB input must be a multiple of 16 bytes');
    }
    const schedule = aesKeySchedule(key);
    const output = new Uint8Array(input.length);
    let previous = iv;
    for (let offset = 0; offset < input.length; offset += 16) {
      const block = new Uint8Array(16);
      for (let i = 0; i < 16; i++) {
        block[i] = input[offset + i] ^ (previous ? previous[i] : 0);
      }
      const encrypted = aesEncryptBlock(block, schedule);
      output.set(encrypted, offset);
      if (mode === 'aes-128-cbc') previous = encrypted;
    }
    return output;
  }

  function readDer(bytes, cursor, tag) {
    if (cursor.at >= bytes.length || bytes[cursor.at++] !== tag) {
      throw new TypeError('Invalid RSA public key');
    }
    if (cursor.at >= bytes.length) throw new TypeError('Invalid RSA public key');
    let length = bytes[cursor.at++];
    if (length & 128) {
      const count = length & 127;
      if (count === 0 || count > 2 || cursor.at + count > bytes.length) {
        throw new TypeError('Invalid RSA public key');
      }
      length = 0;
      for (let i = 0; i < count; i++) length = (length << 8) | bytes[cursor.at++];
      if (length < 128) throw new TypeError('Invalid RSA public key');
    }
    const start = cursor.at;
    const end = start + length;
    if (end > bytes.length) throw new TypeError('Invalid RSA public key');
    cursor.at = end;
    return { start, end, length };
  }

  function readDerInteger(bytes, cursor) {
    const value = readDer(bytes, cursor, 2);
    if (value.length === 0 || bytes[value.start] & 128) {
      throw new TypeError('Invalid RSA public key');
    }
    let start = value.start;
    if (value.length > 1 && bytes[start] === 0) start++;
    let result = 0n;
    for (let i = start; i < value.end; i++) result = (result << 8n) | BigInt(bytes[i]);
    return result;
  }

  function parseRsaPublicKey(value) {
    if (typeof value !== 'string' || value.length > messageLimit) {
      throw new TypeError('Invalid RSA key');
    }
    const clean = value.replace('-----BEGIN PUBLIC KEY-----', '')
      .replace('-----END PUBLIC KEY-----', '').replace(/\s/g, '');
    const der = bufferFrom(clean, 'base64');
    const outer = readDer(der, { at: 0 }, 48);
    const cursor = { at: outer.start };
    const algorithm = readDer(der, cursor, 48);
    const algorithmCursor = { at: algorithm.start };
    const oid = readDer(der, algorithmCursor, 6);
    const rsaOid = [42, 134, 72, 134, 247, 13, 1, 1, 1];
    if (oid.length !== rsaOid.length ||
        rsaOid.some((byte, index) => der[oid.start + index] !== byte)) {
      throw new TypeError('Invalid RSA key');
    }
    if (algorithmCursor.at < algorithm.end) {
      const nullParameter = readDer(der, algorithmCursor, 5);
      if (nullParameter.length !== 0) throw new TypeError('Invalid RSA key');
    }
    if (algorithmCursor.at !== algorithm.end) {
      throw new TypeError('Invalid RSA key');
    }
    const bits = readDer(der, cursor, 3);
    if (cursor.at !== outer.end) throw new TypeError('Invalid RSA key');
    if (bits.length < 2 || der[bits.start] !== 0) throw new TypeError('Invalid RSA key');
    const keyCursor = { at: bits.start + 1 };
    const rsa = readDer(der, keyCursor, 48);
    if (rsa.end !== bits.end) throw new TypeError('Invalid RSA key');
    const numbers = { at: rsa.start };
    const modulus = readDerInteger(der, numbers);
    const exponent = readDerInteger(der, numbers);
    if (numbers.at !== rsa.end) throw new TypeError('Invalid RSA key');
    const modulusBytes = (modulus.toString(16).length + 1) >> 1;
    if (modulusBytes < 64 || modulusBytes > 512 ||
        exponent < 3n || exponent > 0xffffffffn || !(exponent & 1n)) {
      throw new TypeError('Invalid RSA key');
    }
    return { modulus, exponent, modulusBytes };
  }
)LXJS"
R"LXJS(
  function bigIntToBytes(value, length) {
    const output = new Uint8Array(length);
    for (let i = length - 1; i >= 0; i--) {
      output[i] = Number(value & 255n);
      value >>= 8n;
    }
    if (value !== 0n) throw new RangeError('RSA value too large');
    return output;
  }

  function rsaEncrypt(buffer, keyValue) {
    const key = parseRsaPublicKey(keyValue);
    const input = bytesFrom(buffer, 'buffer');
    if (input.length > key.modulusBytes) throw new RangeError('RSA input too large');
    let value = 0n;
    for (const byte of input) value = (value << 8n) | BigInt(byte);
    let result = 1n;
    let factor = value % key.modulus;
    let exponent = key.exponent;
    while (exponent > 0n) {
      if (exponent & 1n) result = (result * factor) % key.modulus;
      exponent >>= 1n;
      if (exponent) factor = (factor * factor) % key.modulus;
    }
    return bigIntToBytes(result, key.modulusBytes);
  }

  function fitsUtf8(value, limit) {
    if (value.length > limit) return false;
    let size = 0;
    for (let i = 0; i < value.length; i++) {
      const code = value.codePointAt(i);
      if (code > 0xffff) i++;
      size += code < 128 ? 1 : code < 2048 ? 2 : code < 65536 ? 3 : 4;
      if (size > limit) return false;
    }
    return true;
  }

  // Snapshot public options once. Dart enforces the final HTTP byte limit
  // after JSON, form or multipart encoding. Only precheck raw body sizes.
  function captureRequest(url, {method = 'get', headers, body, form, formData, binary, timeout}) {
    if (form == null && formData == null) {
      if (typeof body === 'string' && !fitsUtf8(body, requestLimit)) return null;
      if (ArrayBuffer.isView(body) &&
          (!Number.isInteger(body.length) || body.length > requestLimit)) return null;
      if (body?.type === 'Buffer' && (mobileBytes.get(body)?.length ??
          (Array.isArray(body.data) ? body.data.length : 0)) > requestLimit) return null;
    }
    if (ArrayBuffer.isView(body)) body = {type: 'Buffer', data: Array.from(body)};
    const wire = {__proto__: null, method, headers, body, form, formData, binary: binary === true,
      _responseBytes: parameters.env === 'desktop', _followRedirects: parameters.env === 'mobile'};
    if (typeof timeout === 'number' && timeout > 0) wire.timeout = Math.min(timeout, 60000);
    const options = stringify(wire);
    if (typeof options !== 'string') return null;
    const fields = '"url":' + stringify(url) + ',"options":' + options;
    return fields.length <= messageLimit ? fields : null;
  }

  function randomBytes(size) {
    if (!Number.isInteger(size) || size < 0 || size > messageLimit) {
      throw new RangeError('Invalid random byte count');
    }
    const bytes = new Uint8Array(size);
    for (let i = 0; i < size; i++) bytes[i] = Math.floor(Math.random() * 256);
    return bytes;
  }

  function md5(value) {
    if (typeof value !== 'string' || value.length > messageLimit) {
      throw new TypeError('param required a string');
    }
    return md5Hex(bufferFrom(fromUtf8(utf8(value)), 'utf8'));
  }

  const lx = Object.freeze({
    EVENT_NAMES: events,
    env: parameters.env,
    version: '2.0.0',
    currentScriptInfo: Object.freeze({ ...parameters.info, rawScript }),
    utils: Object.freeze({
      buffer: Object.freeze({ from: bufferFrom, bufToString }),
      crypto: Object.freeze({ aesEncrypt, rsaEncrypt, randomBytes, md5 }),
    }),
    on(event, listener) {
      if (event !== events.request || typeof listener !== 'function') {
        return Promise.reject(new Error('The event is not supported: ' + String(event)));
      }
      handler = listener;
      return Promise.resolve();
    },
    send(event, data) {
      if (event === events.updateAlert) {
        if (updateAlertSent) {
          return Promise.reject(new Error('The update alert can only be called once.'));
        }
        updateAlertSent = true;
        if (!data || typeof data !== 'object') return Promise.reject(new Error('parameter format error.'));
        if (typeof data.log !== 'string' || !data.log) {
          return Promise.reject(new Error('log is required.'));
        }
        return Promise.resolve();
      }
      if (event === events.request) return Promise.reject(new Error('Unknown event name: request'));
      if (event !== events.inited) return Promise.reject(new Error('The event is not supported: ' + String(event)));
      if (capabilities) return Promise.reject(new Error('Script is inited'));
      const sources = {};
      for (const platform of ['tx', 'kw', 'kg', 'wy', 'mg']) {
        const item = data?.sources?.[platform];
        if (item?.type !== 'music' || !Array.isArray(item.actions) ||
            !item.actions.includes('musicUrl') || !Array.isArray(item.qualitys)) continue;
        const qualitys = allowedQualities.filter(quality => item.qualitys.includes(quality));
        if (qualitys.length) sources[platform] = { type: 'music', actions: ['musicUrl'], qualitys };
      }
      capabilities = { sources };
      return Promise.resolve();
    },
    request(url, options, callback) {
      if (phase === 'init' && ++initRequests > 12) throw new RangeError('Initialization request limit');
      if (typeof url !== 'string' || url.length > 2048 ||
          !options || typeof options !== 'object' || typeof callback !== 'function') {
        throw new TypeError('Invalid request');
      }
      const allowed = phase === 'play';
      const entry = { callback, active: true, allowed, fields: allowed ? captureRequest(url, options) : null };
      queued.push(entry);
      return () => {
        entry.active = false;
        entry.callback = undefined;
        entry.fields = null;
      };
    },
  });

  function setTimer(callback, delay = 0, ...args) {
    if (typeof callback !== 'function' || timers.size >= 32 || ++timerId > 128) {
      throw new RangeError('Timer limit');
    }
    const ms = Math.max(0, Number(delay) || 0);
    timers.set(timerId, { at: now() + (phase === 'play' ? ms : Math.min(8000, ms)), callback, args });
    return timerId;
  }
  const ignore = () => {};
  for (const [name, value] of Object.entries({
    lx, setTimeout: setTimer, clearTimeout: id => { timers.delete(id); },
    console: Object.freeze({ log: ignore, info: ignore, warn: ignore, error: ignore, debug: ignore }),
  })) {
    Object.defineProperty(globalThis, name, { value, writable: false, configurable: false });
  }

  // Match the mobile preload's dynamic code restriction. The worker still
  // enforces its OS sandbox and the host independently validates all messages.
  const denyCode = () => { throw new TypeError('Dynamic code is unavailable'); };
  for (const prototype of [Function.prototype, Object.getPrototypeOf(async () => {}),
    Object.getPrototypeOf(function* () {}), Object.getPrototypeOf(async function* () {})]) {
    Object.defineProperty(prototype, 'constructor', { value: denyCode, writable: false, configurable: false });
  }
  Object.defineProperty(globalThis, 'eval', { value: denyCode, writable: false, configurable: false });
  Object.defineProperty(globalThis, 'Function', { value: denyCode, writable: false, configurable: false });

  // Motif has already selected the exact tier for this attempt. A QQ aggregate
  // needs the error *in its callback* while it can still try its other backends.
  const exactTier = parameters.event?.action === 'musicUrl' && parameters.event.source === 'tx'
    ? parameters.event.info?.type : null;
  const qqFiles = {m500:'mp3:128k', m800:'mp3:320k', c200:'m4a:128k', c400:'m4a:128k',
    f000:'flac:flac', rs01:'flac:flac24bit'};
  function incompatibleUrl(url) {
    if (!exactTier || typeof url !== 'string') return null;
    const address = /^(?:https?:)?\/\/(?:[\w-]+\.)*qq\.com(?::\d+)?\/([^?#]*)/i.exec(url);
    if (!address) return null;
    let file = address[1].slice(address[1].lastIndexOf('/') + 1);
    try { file = fromUtf8(file).toLowerCase(); } catch { return null; }
    if (/\.(?:mflac\d*|mgg\d*|qmc\w*)$/.test(file)) return 'encrypted_audio';
    const spec = /^(\w{4})[a-z0-9]+\.(mp3|flac|m4a)$/.exec(file);
    if (!spec || !Object.hasOwn(qqFiles, spec[1])) return null;
    const [ext, tier] = qqFiles[spec[1]].split(':');
    return spec[2] === ext && tier !== exactTier ? 'quality_mismatch' : null;
  }

  // Reject only when every plausible address is known bad. Do not drop a
  // mixed response, relative purl, unrecognised proxy or partially scanned tree.
  function incompatibleReply(value) {
    if (!exactTier) return null;
    if (typeof value === 'string' && /^\s*[\[{]/.test(value)) {
      try { value = parse(value); } catch { return null; }
    }
    let left = 256, reason = null;
    function conclusive(item, urlField, depth) {
      if (--left < 0 || depth > 8) return false;
      if (typeof item === 'string') {
        if (!/^(?:https?:)?\/\//i.test(item)) return !urlField || !item.trim();
        if (!urlField) return /\.(?:jpe?g|png|gif|webp|html?)(?:[?#]|$)/i.test(item);
        reason = incompatibleUrl(item);
        return !!reason;
      }
      if (Array.isArray(item)) return item.every(child => conclusive(child, urlField, depth + 1));
      if (item && typeof item === 'object') {
        return Object.keys(item).every(key => conclusive(item[key],
          /^(?:urls?|(?:play|music|listen)_?url|src|purl|wifiurl|data|result)$/i.test(key), depth + 1));
      }
      return true;
    }
    return conclusive(value, true, 0) ? reason : null;
  }

  function deliver(callback, answer) {
    if (answer.response) {
      const wire = answer.response;
      const failure = !wire._binary && incompatibleReply(wire.body);
      if (failure) {
        callback(new Error('Audio candidate rejected (' + failure + ')'), null, null);
        return;
      }
      const resp = {statusCode: wire.statusCode, statusMessage: wire.statusMessage,
        headers: wire.headers, body: wire.body};
      if (typeof wire._rawBase64 === 'string') {
        const raw = bufferFrom(wire._rawBase64, 'base64');
        if (wire._binary) resp.body = parameters.env === 'mobile'
          ? mobileBuffer(raw) : raw;
        if (parameters.env === 'desktop') {
          resp.raw = raw;
          resp.bytes = raw.length;
        }
      }
      callback(null, resp, resp.body);
    } else {
      callback(new Error(answer.error === 'timeout' ? 'Aborted' : 'LX request failed'), null, null);
    }
  }

  return response => {
    if (response !== undefined) {
      const answer = parse(response);
      if (answer.pending !== true) {
        const entry = active.get(answer.id);
        if (!entry) return 'D{"error":"script"}';
        active.delete(answer.id);
        const callback = entry.callback;
        entry.callback = undefined;
        if (entry.active && !result) deliver(callback, answer);
        // Drain Promise jobs before admitting more work (e.g. a race winner).
        return 'T';
      }
    }
    for (const [id, entry] of active) {
      if (entry.active && !result) continue;
      active.delete(id);
      entry.callback = undefined;
      return 'X' + id;
    }
    if (result) return 'D' + stringify(result);
    // A timer or the offline startup callback can still install the handler
    // after inited. Drain these with the initialization limits in force.
    if (phase === 'init' && capabilities && typeof handler === 'function') {
      if (!parameters.event) return 'D' + stringify({ capabilities });
      const { source, action, info } = parameters.event;
      if (action !== 'musicUrl' || !Object.hasOwn(capabilities.sources, source) ||
          !capabilities.sources[source].qualitys.includes(info.type)) {
        return 'D{"error":"unsupported"}';
      }
      // Settle queued startup requests through the denial callback below.
      // They remain ineligible for network access after switching to play.
      timers.clear();
      phase = 'dispatch';
      return 'S'; // Arm the native musicUrl deadline before entering user code.
    }
    if (phase === 'dispatch') {
      phase = 'play';
      // Only fixed categories cross the process boundary, never the script's text.
      const failed = error => {
        const message = typeof error === 'string' ? error : error?.message;
        result = { error: message === '\u670d\u52a1\u5668\u7e41\u5fd9' ? 'rateLimited' :
          message === '\u53d6\u6d88http\u8bf7\u6c42' ? 'cancelled' : 'unavailable' };
      };
      try {
        Promise.resolve(handler.call(lx, parameters.event)).then(url => {
          result = typeof url === 'string' && url.length <= 2048 && /^https?:\/\//i.test(url) && !incompatibleUrl(url)
            ? { url } : { error: 'unavailable' };
        }, failed);
      } catch (error) { failed(error); }
      return 'T';
    }
    for (const [id, timer] of timers) {
      if (timer.at > now()) continue;
      timers.delete(id);
      timer.callback(...timer.args);
      return 'T';
    }
    // Independent requests can overlap, but never invent a candidate for
    // a script that is still awaiting the preceding one. Slots are reusable;
    // the IPC window is not a lifetime allowance for this song.
    while (active.size < maxInFlight && queued.length) {
      const entry = queued.shift();
      if (!entry.active) continue;
      if (!entry.allowed) {
        const callback = entry.callback;
        entry.callback = undefined;
        entry.fields = null;
        callback(new Error('LX request unavailable during initialization'), null, null);
        return 'T';
      }
      if (entry.fields === null) return 'D{"error":"script"}';
      const id = ++issued;
      const body = '{"id":' + id + ',' + entry.fields + '}';
      entry.fields = null;
      if (!fitsUtf8(body, messageLimit - 1)) return 'D{"error":"script"}';
      active.set(id, entry);
      return 'Q' + body;
    }
    if (active.size) return 'P';
    return timers.size ? 'W' : 'D{"error":"init"}';
  };
}
)LXJS"
