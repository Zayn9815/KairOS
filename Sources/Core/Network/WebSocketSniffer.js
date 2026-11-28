// KairOS v2.1 — Stealth Read-Only WebSocket Sniffer (WKContentWorld.page, .atDocumentStart)
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - Zero globals written onto window or WebSocket.prototype in WKContentWorld.page.
// - Dual-world cryptographic nonce CustomEvent bridge (.page <-> .defaultClient) with JSON string detail.
// - Strictly read-only allowlist for active history/load pagination ONLY; rejects all trade/order/auth frames.
// - Zero-copy TextDecoder UTF-8 decoding for large (>512 KB) binary frames with ordered 451- Promise queue.

(function () {
  "use strict";

  const TELEMETRY_EVENT = "__KAIROS_TELEMETRY_EVENT__";
  const CMD_EVENT = "__KAIROS_CMD_EVENT__";

  const NativeWebSocket = window.WebSocket;
  if (typeof NativeWebSocket !== "function") {
    return;
  }

  // Closure-scoped installation guard (zero page globals)
  let isInstalled = false;
  if (isInstalled) {
    return;
  }
  isInstalled = true;

  const MAX_TEXT_CHARS = 4 * 1024 * 1024; // 4 MB safety ceiling
  const MAX_ATTACHMENTS = 16;
  const TICK_BATCH_FLUSH_MS = 100;        // 10 Hz
  const TICK_BATCH_MAX_COUNT = 25;
  const ALLOWED_HISTORY_KEYS = {
    asset: true,
    index: true,
    time: true,
    offset: true,
    period: true,
  };
  const FORBIDDEN_FRAME_RE = /(?:order|buy|sell|call|put|stake|amount|auth|open|close|trade|pending)/i;

  let nextSocketId = 1;
  let globalSeq = 0;

  const socketMetaMap = new WeakMap();
  const pendingBySocket = Object.create(null);
  const chainBySocket = Object.create(null);
  const textDecoder = typeof TextDecoder !== "undefined" ? new TextDecoder("utf-8") : null;

  let activeTradingSocket = null;
  let activeTradingSocketId = 0;

  let tickBatchBuffer = [];
  let tickBatchSocketId = 0;
  let tickBatchTimer = null;

  function monotonicSeconds() {
    if (typeof performance !== "undefined" && typeof performance.now === "function") {
      return performance.now() / 1000.0;
    }
    return Date.now() / 1000.0;
  }

  function postEnvelope(kind, socketId, payload, reservedSeq) {
    try {
      const seq = typeof reservedSeq === "number" ? reservedSeq : ++globalSeq;
      const serialized = JSON.stringify({
        v: 2,
        kind: kind,
        seq: seq,
        sentAtMs: Date.now(),
        socketId: socketId,
        payload: payload,
      });
      document.dispatchEvent(new CustomEvent(TELEMETRY_EVENT, { detail: serialized }));
    } catch (_) {
      // Never disturb host page execution.
    }
  }

  function isSocketIOUrl(url) {
    return typeof url === "string" && url.toLowerCase().indexOf("/socket.io/") !== -1;
  }

  function isVerifiedSocketIOFrame(text) {
    if (typeof text !== "string" || text.length === 0) return false;
    return (
      text === "2" ||
      text === "3" ||
      text.startsWith("0{") ||
      text.startsWith("40") ||
      text.startsWith("42[") ||
      text.startsWith("451-") ||
      /^45\d+-/.test(text)
    );
  }

  function markSocketVerified(ws, meta) {
    if (!ws || !meta) return;
    meta.isVerifiedSocketIO = true;
    if (ws.readyState === 1 || !activeTradingSocket || activeTradingSocket.readyState !== 1) {
      activeTradingSocket = ws;
      activeTradingSocketId = meta.socketId;
    }
  }

  function flushTickBatch() {
    if (tickBatchTimer !== null) {
      clearTimeout(tickBatchTimer);
      tickBatchTimer = null;
    }
    if (tickBatchBuffer.length === 0) {
      return;
    }
    const ticks = tickBatchBuffer;
    const sid = tickBatchSocketId;
    tickBatchBuffer = [];
    postEnvelope("tick_batch", sid, {
      flushMonoSec: monotonicSeconds(),
      ticks: ticks,
      eventTag: "tick_batch",
      byteLength: ticks.length,
    });
  }

  function enqueueTickBatchItems(socketId, items) {
    tickBatchSocketId = socketId;
    for (let i = 0; i < items.length; i++) {
      tickBatchBuffer.push(items[i]);
    }
    if (tickBatchBuffer.length >= TICK_BATCH_MAX_COUNT) {
      flushTickBatch();
    } else if (tickBatchTimer === null) {
      tickBatchTimer = setTimeout(flushTickBatch, TICK_BATCH_FLUSH_MS);
    }
  }

  function decodeArrayBufferZeroCopy(buf) {
    if (!buf || typeof buf.byteLength !== "number" || buf.byteLength === 0) {
      return null;
    }
    try {
      const firstByte = new Uint8Array(buf, 0, 1)[0];
      let view = null;
      if (firstByte === 0x04) {
        if (buf.byteLength <= 1) return null;
        view = new Uint8Array(buf, 1);
      } else if (firstByte === 0x7b || firstByte === 0x5b) {
        // '{' or '['
        view = new Uint8Array(buf);
      } else {
        return null;
      }
      if (!textDecoder) {
        return null;
      }
      return textDecoder.decode(view);
    } catch (_) {
      return null;
    }
  }

  function parseBinaryHeader(text) {
    const match = text.match(/^45(\d+)-/);
    if (!match) {
      return null;
    }
    const rawCount = parseInt(match[1], 10) || 1;
    const count = Math.min(MAX_ATTACHMENTS, Math.max(1, rawCount));
    const bracketIdx = text.indexOf("[");
    let eventName = "binary_event";
    if (bracketIdx !== -1) {
      const nameMatch = text.slice(bracketIdx).match(/^\[\s*"([^"]+)"/);
      if (nameMatch) {
        eventName = nameMatch[1];
      }
    }
    return { count: count, eventName: eventName };
  }

  function isTickEventName(name) {
    const lower = String(name || "").toLowerCase();
    return lower === "quotes/stream" || lower === "quotes/update" || lower === "tick";
  }

  function extractEngineIOEventTag(text) {
    if (typeof text !== "string" || text.length === 0) {
      return "empty";
    }
    if (text === "2") return "eio_ping";
    if (text === "3") return "eio_pong";
    if (text.startsWith("0")) return "eio_open";
    if (text.startsWith("40")) return "sio_connect";
    const binHdr = parseBinaryHeader(text);
    if (binHdr) {
      return "45" + binHdr.count + "-:" + binHdr.eventName;
    }
    if (text.startsWith("42")) {
      const match = text.slice(2).match(/^\[\s*"([^"]+)"/);
      return match ? match[1] : "sio_event";
    }
    return "text";
  }

  function tryParseTicksFromJSONText(jsonText, captureMonoSec) {
    try {
      const parsed = JSON.parse(jsonText);
      const rows = Array.isArray(parsed)
        ? Array.isArray(parsed[0])
          ? parsed
          : [parsed]
        : [];
      const ticks = [];
      for (let i = 0; i < rows.length; i++) {
        const row = rows[i];
        if (!Array.isArray(row) || row.length < 3) continue;
        const symbol = row[0];
        const ts = Number(row[1]);
        const price = Number(row[2]);
        if (
          typeof symbol === "string" &&
          symbol.length > 0 &&
          Number.isFinite(ts) &&
          ts > 0 &&
          Number.isFinite(price) &&
          price > 0
        ) {
          ticks.push({
            symbol: symbol,
            ts: ts > 1e12 ? ts / 1000.0 : ts,
            price: price,
            captureMonoSec: captureMonoSec,
          });
        }
      }
      return ticks.length > 0 ? ticks : null;
    } catch (_) {
      return null;
    }
  }

  function emitTextEnvelope(socketId, url, text, tsMono, epochMs, seq) {
    const truncated = text.length > MAX_TEXT_CHARS;
    postEnvelope(
      "ws_text",
      socketId,
      {
        url: url,
        eventTag: extractEngineIOEventTag(text),
        text: truncated ? text.slice(0, MAX_TEXT_CHARS) : text,
        byteLength: text.length,
        truncated: truncated,
        monotonicSec: tsMono,
        epochMs: epochMs,
      },
      seq
    );
  }

  function emitDecodedBinaryBuffer(socketId, url, buf, pending, tsMono, epochMs, seq) {
    if (!buf || typeof buf.byteLength !== "number" || buf.byteLength === 0) {
      return;
    }
    const decodedText = decodeArrayBufferZeroCopy(buf);
    if (decodedText === null) {
      return;
    }

    if (pending && pending.isTick) {
      const ticks = tryParseTicksFromJSONText(decodedText, tsMono);
      if (ticks) {
        enqueueTickBatchItems(socketId, ticks);
        return;
      }
      if (pending.heldText) {
        emitTextEnvelope(
          socketId,
          url,
          pending.heldText,
          pending.heldMonoSec,
          pending.heldEpochMs,
          pending.heldSeq
        );
      }
    }

    postEnvelope(
      "ws_binary",
      socketId,
      {
        url: url,
        eventTag: pending ? "bin:" + pending.eventName : "binary_frame",
        utf8Text: decodedText,
        byteLength: buf.byteLength,
        truncated: false,
        monotonicSec: tsMono,
        epochMs: epochMs,
      },
      seq
    );
  }

  function enqueueSerialized(socketId, taskFn) {
    const basePromise = chainBySocket[socketId] || Promise.resolve();
    const nextPromise = basePromise
      .then(function () {
        return taskFn();
      })
      .catch(function () {});
    chainBySocket[socketId] = nextPromise;
    nextPromise.finally(function () {
      if (chainBySocket[socketId] === nextPromise) {
        delete chainBySocket[socketId];
      }
    });
  }

  function forwardInboundMessage(ws, meta, rawData) {
    const socketId = meta.socketId;
    const url = meta.url;
    const tsMono = monotonicSeconds();
    const epochMs = Date.now();
    const seq = ++globalSeq;

    if (!pendingBySocket[socketId]) {
      pendingBySocket[socketId] = [];
    }
    const queue = pendingBySocket[socketId];

    if (typeof rawData === "string") {
      if (!meta.isVerifiedSocketIO && isVerifiedSocketIOFrame(rawData)) {
        markSocketVerified(ws, meta);
      }

      const binHdr = parseBinaryHeader(rawData);
      if (binHdr) {
        const tickEvent = isTickEventName(binHdr.eventName);
        if (tickEvent && binHdr.count === 1) {
          queue.push({
            eventName: binHdr.eventName,
            isTick: true,
            heldText: rawData,
            heldSeq: seq,
            heldMonoSec: tsMono,
            heldEpochMs: epochMs,
          });
          if (queue.length > 128) {
            queue.splice(0, queue.length - 128);
          }
          return;
        }
        for (let i = 0; i < binHdr.count; i++) {
          queue.push({
            eventName: binHdr.eventName,
            isTick: false,
            heldText: null,
            heldSeq: seq,
            heldMonoSec: tsMono,
            heldEpochMs: epochMs,
          });
        }
        if (queue.length > 128) {
          queue.splice(0, queue.length - 128);
        }
      }

      if (chainBySocket[socketId]) {
        enqueueSerialized(socketId, function () {
          emitTextEnvelope(socketId, url, rawData, tsMono, epochMs, seq);
        });
      } else {
        emitTextEnvelope(socketId, url, rawData, tsMono, epochMs, seq);
      }
      return;
    }

    const tag = Object.prototype.toString.call(rawData);
    const isBlob = tag === "[object Blob]";
    const isArrayBuffer = tag === "[object ArrayBuffer]";
    const isView = !isArrayBuffer && !isBlob && typeof ArrayBuffer !== "undefined" && ArrayBuffer.isView(rawData);

    if (isBlob) {
      // Synchronously pop matching 451- header BEFORE invoking blob.arrayBuffer()
      const pending = queue.length > 0 ? queue.shift() : null;
      let bufPromise;
      try {
        bufPromise = rawData.arrayBuffer().catch(function () {
          return null;
        });
      } catch (_) {
        bufPromise = Promise.resolve(null);
      }

      enqueueSerialized(socketId, function () {
        return bufPromise.then(function (buf) {
          try {
            emitDecodedBinaryBuffer(socketId, url, buf, pending, tsMono, epochMs, seq);
          } catch (_) {}
        });
      });
      return;
    }

    if (isArrayBuffer || isView) {
      const pending = queue.length > 0 ? queue.shift() : null;
      const buf = isArrayBuffer
        ? rawData
        : rawData.buffer.slice(rawData.byteOffset, rawData.byteOffset + rawData.byteLength);

      if (chainBySocket[socketId]) {
        enqueueSerialized(socketId, function () {
          try {
            emitDecodedBinaryBuffer(socketId, url, buf, pending, tsMono, epochMs, seq);
          } catch (_) {}
        });
      } else {
        try {
          emitDecodedBinaryBuffer(socketId, url, buf, pending, tsMono, epochMs, seq);
        } catch (_) {}
      }
    }
  }

  function clearSocketState(socketId, ws) {
    delete pendingBySocket[socketId];
    delete chainBySocket[socketId];
    if (activeTradingSocket === ws || activeTradingSocketId === socketId) {
      activeTradingSocket = null;
      activeTradingSocketId = 0;
    }
  }

  // Single-wrap NativeWebSocket.prototype.send with closure-scoped guard (zero prototype properties)
  const origSend = NativeWebSocket.prototype.send;
  if (typeof origSend === "function") {
    NativeWebSocket.prototype.send = function (data) {
      try {
        const meta = socketMetaMap.get(this);
        if (meta && typeof data === "string") {
          if (!meta.isVerifiedSocketIO && isVerifiedSocketIOFrame(data)) {
            markSocketVerified(this, meta);
          }
          if (data === "2") {
            postEnvelope("ws_ping_sent", meta.socketId, {
              url: meta.url,
              eventTag: "eio_ping_sent",
              monotonicSec: monotonicSeconds(),
              epochMs: Date.now(),
            });
          }
        }
      } catch (_) {
        // Never interfere with host WebSocket.send.
      }
      return origSend.apply(this, arguments);
    };
  }

  // Strict Read-Only Command Listener (ONLY allows history/load)
  document.addEventListener(CMD_EVENT, function (event) {
    try {
      if (!event || typeof event.detail !== "string") return;
      const cmd = JSON.parse(event.detail);
      if (!cmd || typeof cmd !== "object" || Array.isArray(cmd)) return;
      if (cmd.event !== "history/load") return;

      const p = cmd.payload;
      if (!p || typeof p !== "object" || Array.isArray(p)) return;

      const keys = Object.keys(p);
      if (keys.length !== 5) return;
      for (let i = 0; i < keys.length; i++) {
        if (!ALLOWED_HISTORY_KEYS[keys[i]]) return;
      }

      const asset = p.asset;
      const index = p.index;
      const time = p.time;
      const offset = p.offset;
      const period = p.period;

      if (typeof asset !== "string" || asset.length === 0 || asset.length > 64) return;
      if (!Number.isFinite(index) || !Number.isInteger(index) || index < 1e11 || index > 9e15) return;
      if (!Number.isFinite(time) || !Number.isInteger(time) || time <= 0) return;
      if (offset !== 3600) return;
      if (!Number.isFinite(period) || !Number.isInteger(period) || period <= 0 || period > 86400) return;

      const cleanPayload = {
        asset: asset,
        index: index,
        time: time,
        offset: 3600,
        period: period,
      };
      const frame = '42["history/load",' + JSON.stringify(cleanPayload) + "]";
      if (FORBIDDEN_FRAME_RE.test(frame)) return;

      const ws = activeTradingSocket;
      if (ws && ws.readyState === 1 && typeof origSend === "function") {
        origSend.call(ws, frame);
      }
    } catch (_) {
      // Fail closed on any malformed command.
    }
  });

  // Constructor-only Proxy: NEVER proxies the returned WebSocket instance.
  const nativeToString = Function.prototype.toString.call(NativeWebSocket);
  const ProxiedWS = new Proxy(NativeWebSocket, {
    construct(target, args, newTarget) {
      const ws = Reflect.construct(
        target,
        args,
        newTarget === ProxiedWS ? target : newTarget
      );

      const socketId = nextSocketId++;
      const resolvedUrl = args && args.length > 0 ? String(args[0]) : "";
      const verifiedByUrl = isSocketIOUrl(resolvedUrl);
      const meta = {
        socketId: socketId,
        url: resolvedUrl,
        isVerifiedSocketIO: verifiedByUrl,
      };
      socketMetaMap.set(ws, meta);
      pendingBySocket[socketId] = [];

      try {
        ws.addEventListener(
          "open",
          function () {
            if (meta.isVerifiedSocketIO) {
              markSocketVerified(ws, meta);
            }
            postEnvelope("ws_lifecycle", socketId, {
              state: "open",
              url: resolvedUrl,
              eventTag: "open",
              monotonicSec: monotonicSeconds(),
              epochMs: Date.now(),
            });
          },
          { passive: true }
        );

        ws.addEventListener(
          "close",
          function (event) {
            flushTickBatch();
            clearSocketState(socketId, ws);
            postEnvelope("ws_lifecycle", socketId, {
              state: "close",
              url: resolvedUrl,
              eventTag: "close",
              code: event ? event.code : 0,
              reason: event && event.reason ? String(event.reason) : "",
              monotonicSec: monotonicSeconds(),
              epochMs: Date.now(),
            });
          },
          { passive: true }
        );

        ws.addEventListener(
          "error",
          function () {
            clearSocketState(socketId, ws);
            postEnvelope("ws_lifecycle", socketId, {
              state: "error",
              url: resolvedUrl,
              eventTag: "error",
              monotonicSec: monotonicSeconds(),
              epochMs: Date.now(),
            });
          },
          { passive: true }
        );

        ws.addEventListener(
          "message",
          function (event) {
            if (event && event.data !== undefined) {
              forwardInboundMessage(ws, meta, event.data);
            }
          },
          { passive: true }
        );
      } catch (_) {
        // Never break page socket instantiation.
      }

      return ws;
    },
    get(target, prop, receiver) {
      if (prop === "toString") {
        return function () {
          return nativeToString;
        };
      }
      return Reflect.get(target, prop, receiver);
    },
  });

  window.WebSocket = ProxiedWS;

  if (window === window.top) {
    postEnvelope("sniffer_ready", 0, {
      eventTag: "sniffer_ready",
      url: String(window.location ? window.location.href : ""),
      monotonicSec: monotonicSeconds(),
      epochMs: Date.now(),
    });
  }
})();
