// Kairos v2 — Passive Read-Only WebSocket Sniffer (WKContentWorld.page, .atDocumentStart)
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - Constructor-only Proxy on window.WebSocket (never proxies the returned WebSocket instance).
// - NEVER modifies, blocks, delays, or injects outbound WebSocket frames.
// - Observes inbound WebSocket messages, connection lifecycle, and outbound Engine.IO "2" pings
//   via single-wrap NativeWebSocket.prototype.send tap; routes all telemetry through qxTelemetry (v2 envelope).

(function () {
  "use strict";

  if (window.__kairosSnifferInstalled === true) {
    return;
  }
  Object.defineProperty(window, "__kairosSnifferInstalled", {
    value: true,
    writable: false,
    configurable: false,
  });

  const NativeWebSocket = window.WebSocket;
  if (typeof NativeWebSocket !== "function") {
    return;
  }

  const MAX_TEXT_PREVIEW_CHARS = 524288; // 512 KB
  const MAX_BINARY_BYTES = 524288;       // 512 KB
  const TICK_BATCH_FLUSH_MS = 100;       // 10 Hz
  const TICK_BATCH_MAX_COUNT = 25;

  let nextSocketId = 1;
  let globalSeq = 0;

  const socketMetaMap = new WeakMap();
  const pendingBySocket = Object.create(null);
  const chainBySocket = Object.create(null);
  const textDecoder = typeof TextDecoder !== "undefined" ? new TextDecoder("utf-8") : null;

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
      const webkit = window.webkit;
      if (
        webkit &&
        webkit.messageHandlers &&
        webkit.messageHandlers.qxTelemetry
      ) {
        const seq = typeof reservedSeq === "number" ? reservedSeq : ++globalSeq;
        webkit.messageHandlers.qxTelemetry.postMessage({
          v: 2,
          kind: kind,
          seq: seq,
          sentAtMs: Date.now(),
          socketId: socketId,
          payload: payload,
        });
      }
    } catch (_) {
      // Never disturb host page execution if native handler is unavailable.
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
    postEnvelope(
      "tick_batch",
      sid,
      {
        flushMonoSec: monotonicSeconds(),
        ticks: ticks,
        eventTag: "tick_batch",
        byteLength: ticks.length,
      }
    );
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

  function arrayBufferToBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    const totalLength = bytes.byteLength;
    if (totalLength > MAX_BINARY_BYTES) {
      return {
        base64: "",
        byteLength: totalLength,
        truncated: true,
      };
    }
    let binary = "";
    const chunkSize = 0x8000;
    for (let offset = 0; offset < totalLength; offset += chunkSize) {
      const slice = bytes.subarray(offset, Math.min(offset + chunkSize, totalLength));
      binary += String.fromCharCode.apply(null, slice);
    }
    return {
      base64: btoa(binary),
      byteLength: totalLength,
      truncated: false,
    };
  }

  function decodeBufferToString(buffer) {
    const bytes = new Uint8Array(buffer);
    const view = bytes.byteLength > 0 && bytes[0] === 0x04 ? bytes.subarray(1) : bytes;
    if (textDecoder) {
      return textDecoder.decode(view);
    }
    let out = "";
    const chunkSize = 0x8000;
    for (let offset = 0; offset < view.byteLength; offset += chunkSize) {
      const slice = view.subarray(offset, Math.min(offset + chunkSize, view.byteLength));
      out += String.fromCharCode.apply(null, slice);
    }
    return out;
  }

  function parseBinaryHeader(text) {
    const match = text.match(/^45(\d+)-/);
    if (!match) {
      return null;
    }
    const count = Math.max(1, parseInt(match[1], 10) || 1);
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

  function tryDecodeTicksFromBinary(buffer, captureMonoSec) {
    try {
      if (buffer.byteLength > MAX_BINARY_BYTES) {
        return null;
      }
      const jsonText = decodeBufferToString(buffer);
      const parsed = JSON.parse(jsonText);
      const rows = Array.isArray(parsed)
        ? (Array.isArray(parsed[0]) ? parsed : [parsed])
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

  function handleDecodedInbound(socketId, url, data, tsMono, epochMs, seq) {
    if (!pendingBySocket[socketId]) {
      pendingBySocket[socketId] = [];
    }
    const queue = pendingBySocket[socketId];

    if (typeof data === "string") {
      const binHdr = parseBinaryHeader(data);
      if (binHdr) {
        const tickEvent = isTickEventName(binHdr.eventName);
        if (tickEvent && binHdr.count === 1) {
          // Hold ws_text; suppress both text and binary if JS decodes into tick_batch cleanly.
          queue.push({
            eventName: binHdr.eventName,
            isTick: true,
            heldText: data,
            heldSeq: seq,
            heldMonoSec: tsMono,
            heldEpochMs: epochMs,
          });
          if (queue.length > 128) {
            queue.splice(0, queue.length - 128);
          }
          return;
        }
        // Non-tick 45N- frame: record N binary slots and forward header untouched to Swift.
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

      const truncated = data.length > MAX_TEXT_PREVIEW_CHARS;
      postEnvelope(
        "ws_text",
        socketId,
        {
          url: url,
          eventTag: extractEngineIOEventTag(data),
          text: truncated ? data.slice(0, MAX_TEXT_PREVIEW_CHARS) : data,
          byteLength: data.length,
          truncated: truncated,
          monotonicSec: tsMono,
          epochMs: epochMs,
        },
        seq
      );
      return;
    }

    if (data instanceof ArrayBuffer) {
      const pending = queue.length > 0 ? queue.shift() : null;

      if (pending && pending.isTick) {
        const ticks = tryDecodeTicksFromBinary(data, tsMono);
        if (ticks) {
          enqueueTickBatchItems(socketId, ticks);
          return;
        }
        // Fallback: forward held ws_text header first, then binary/truncated marker so Swift stays in sync.
        if (pending.heldText) {
          const textTrunc = pending.heldText.length > MAX_TEXT_PREVIEW_CHARS;
          postEnvelope(
            "ws_text",
            socketId,
            {
              url: url,
              eventTag: extractEngineIOEventTag(pending.heldText),
              text: textTrunc ? pending.heldText.slice(0, MAX_TEXT_PREVIEW_CHARS) : pending.heldText,
              byteLength: pending.heldText.length,
              truncated: textTrunc,
              monotonicSec: pending.heldMonoSec,
              epochMs: pending.heldEpochMs,
            },
            pending.heldSeq
          );
        }
      }

      const encoded = arrayBufferToBase64(data);
      postEnvelope(
        "ws_binary",
        socketId,
        {
          url: url,
          eventTag: pending ? "bin:" + pending.eventName : "binary_frame",
          base64: encoded.base64,
          byteLength: encoded.byteLength,
          truncated: encoded.truncated,
          monotonicSec: tsMono,
          epochMs: epochMs,
        },
        seq
      );
    }
  }

  function forwardInboundMessage(socketId, url, rawData) {
    const tsMono = monotonicSeconds();
    const epochMs = Date.now();
    const seq = ++globalSeq;

    const existingChain = chainBySocket[socketId];
    const isBlob = typeof Blob !== "undefined" && rawData instanceof Blob;

    if (!isBlob && !existingChain) {
      handleDecodedInbound(socketId, url, rawData, tsMono, epochMs, seq);
      return;
    }

    const basePromise = existingChain || Promise.resolve();
    let nextPromise;
    if (isBlob) {
      const bufPromise = rawData.arrayBuffer().catch(function () {
        return null;
      });
      nextPromise = basePromise
        .then(function () {
          return bufPromise;
        })
        .then(function (buf) {
          if (buf) {
            handleDecodedInbound(socketId, url, buf, tsMono, epochMs, seq);
          }
        })
        .catch(function () {});
    } else {
      nextPromise = basePromise
        .then(function () {
          handleDecodedInbound(socketId, url, rawData, tsMono, epochMs, seq);
        })
        .catch(function () {});
    }

    chainBySocket[socketId] = nextPromise;
    nextPromise.finally(function () {
      if (chainBySocket[socketId] === nextPromise) {
        delete chainBySocket[socketId];
      }
    });
  }

  function clearSocketState(socketId) {
    delete pendingBySocket[socketId];
    delete chainBySocket[socketId];
  }

  // Single-wrap NativeWebSocket.prototype.send to passively observe Engine.IO "2" ping frames.
  if (!NativeWebSocket.prototype.__kairosPingTapInstalled) {
    const origSend = NativeWebSocket.prototype.send;
    if (typeof origSend === "function") {
      Object.defineProperty(NativeWebSocket.prototype, "__kairosPingTapInstalled", {
        value: true,
        writable: false,
        configurable: false,
      });
      NativeWebSocket.prototype.send = function (data) {
        try {
          if (data === "2") {
            const meta = socketMetaMap.get(this);
            if (meta) {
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
  }

  // Constructor-only passive Proxy: NEVER proxies the returned WebSocket instance.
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
      socketMetaMap.set(ws, { socketId: socketId, url: resolvedUrl });
      pendingBySocket[socketId] = [];

      try {
        ws.addEventListener(
          "open",
          function () {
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
            clearSocketState(socketId);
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
            clearSocketState(socketId);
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
              forwardInboundMessage(socketId, resolvedUrl, event.data);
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
