// Kairos — Passive Read-Only WebSocket Sniffer (WKContentWorld.page, .atDocumentStart)
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - NEVER modifies, blocks, delays, or injects outbound WebSocket frames.
// - NEVER mutates DOM elements, never clicks buttons, never edits stake or expiry inputs.
// - Purely observes inbound WebSocket messages, connection lifecycle, and read-only
//   DOM sentiment text (for Day-1 Protocol Spike check (g)) and mirrors telemetry to
//   window.webkit.messageHandlers.qxTelemetry.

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

  const MAX_TEXT_PREVIEW_CHARS = 32768;
  const MAX_BINARY_BYTES = 524288;
  let nextSocketId = 1;

  function postTelemetry(payload) {
    try {
      const webkit = window.webkit;
      if (
        webkit &&
        webkit.messageHandlers &&
        webkit.messageHandlers.qxTelemetry
      ) {
        webkit.messageHandlers.qxTelemetry.postMessage(payload);
      }
    } catch (_) {
      // Never disturb host page execution if native handler is unavailable.
    }
  }

  function monotonicSeconds() {
    if (typeof performance !== "undefined" && typeof performance.now === "function") {
      return performance.now() / 1000.0;
    }
    return Date.now() / 1000.0;
  }

  function arrayBufferToBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    const totalLength = bytes.byteLength;
    const cappedLength = Math.min(totalLength, MAX_BINARY_BYTES);
    let binary = "";
    const chunkSize = 0x8000;
    for (let offset = 0; offset < cappedLength; offset += chunkSize) {
      const slice = bytes.subarray(offset, Math.min(offset + chunkSize, cappedLength));
      binary += String.fromCharCode.apply(null, slice);
    }
    return {
      base64: btoa(binary),
      byteLength: totalLength,
      truncated: totalLength > MAX_BINARY_BYTES,
    };
  }

  function extractEngineIOEventTag(text) {
    if (typeof text !== "string" || text.length === 0) {
      return "empty";
    }
    if (text === "2") return "eio_ping";
    if (text === "3") return "eio_pong";
    if (text.startsWith("0")) return "eio_open";
    if (text.startsWith("40")) return "sio_connect";
    if (text.startsWith("451-")) {
      const bracketIdx = text.indexOf("[");
      if (bracketIdx !== -1) {
        const match = text.slice(bracketIdx).match(/^\[\s*"([^"]+)"/);
        return match ? "451-:" + match[1] : "451-binary-header";
      }
      return "451-binary-header";
    }
    if (text.startsWith("42")) {
      const match = text.slice(2).match(/^\[\s*"([^"]+)"/);
      return match ? match[1] : "sio_event";
    }
    return "text";
  }

  function forwardInboundMessage(socketId, url, data) {
    const ts = monotonicSeconds();
    const epochMs = Date.now();

    if (typeof data === "string") {
      const truncated = data.length > MAX_TEXT_PREVIEW_CHARS;
      postTelemetry({
        kind: "ws_inbound_text",
        socketId: socketId,
        url: url,
        eventTag: extractEngineIOEventTag(data),
        payload: truncated ? data.slice(0, MAX_TEXT_PREVIEW_CHARS) : data,
        byteLength: data.length,
        truncated: truncated,
        monotonicSec: ts,
        epochMs: epochMs,
      });
      return;
    }

    if (data instanceof ArrayBuffer) {
      const encoded = arrayBufferToBase64(data);
      postTelemetry({
        kind: "ws_inbound_binary",
        socketId: socketId,
        url: url,
        eventTag: "binary_frame",
        base64: encoded.base64,
        byteLength: encoded.byteLength,
        truncated: encoded.truncated,
        monotonicSec: ts,
        epochMs: epochMs,
      });
      return;
    }

    if (typeof Blob !== "undefined" && data instanceof Blob) {
      data
        .arrayBuffer()
        .then(function (buf) {
          const encoded = arrayBufferToBase64(buf);
          postTelemetry({
            kind: "ws_inbound_binary",
            socketId: socketId,
            url: url,
            eventTag: "binary_blob",
            base64: encoded.base64,
            byteLength: encoded.byteLength,
            truncated: encoded.truncated,
            monotonicSec: ts,
            epochMs: epochMs,
          });
        })
        .catch(function () {});
    }
  }

  function KairosObservedWebSocket(url, protocols) {
    const ws =
      arguments.length > 1
        ? new NativeWebSocket(url, protocols)
        : new NativeWebSocket(url);

    const socketId = nextSocketId++;
    const resolvedUrl = String(url);

    // Passive lifecycle & inbound listeners only; never wraps or mutates ws.send().
    try {
      ws.addEventListener("open", function () {
        postTelemetry({
          kind: "ws_lifecycle",
          state: "open",
          socketId: socketId,
          url: resolvedUrl,
          monotonicSec: monotonicSeconds(),
          epochMs: Date.now(),
        });
      });

      ws.addEventListener("close", function (event) {
        postTelemetry({
          kind: "ws_lifecycle",
          state: "close",
          socketId: socketId,
          url: resolvedUrl,
          code: event ? event.code : 0,
          reason: event && event.reason ? String(event.reason) : "",
          monotonicSec: monotonicSeconds(),
          epochMs: Date.now(),
        });
      });

      ws.addEventListener("error", function () {
        postTelemetry({
          kind: "ws_lifecycle",
          state: "error",
          socketId: socketId,
          url: resolvedUrl,
          monotonicSec: monotonicSeconds(),
          epochMs: Date.now(),
        });
      });

      ws.addEventListener("message", function (event) {
        if (event && event.data !== undefined) {
          forwardInboundMessage(socketId, resolvedUrl, event.data);
        }
      });
    } catch (_) {
      // Never break page socket instantiation.
    }

    return ws;
  }

  KairosObservedWebSocket.prototype = NativeWebSocket.prototype;
  Object.setPrototypeOf(KairosObservedWebSocket, NativeWebSocket);

  // Preserve standard WebSocket static constants (CONNECTING, OPEN, CLOSING, CLOSED).
  ["CONNECTING", "OPEN", "CLOSING", "CLOSED"].forEach(function (constantName) {
    if (constantName in NativeWebSocket) {
      Object.defineProperty(KairosObservedWebSocket, constantName, {
        value: NativeWebSocket[constantName],
        writable: false,
        enumerable: true,
        configurable: false,
      });
    }
  });

  window.WebSocket = KairosObservedWebSocket;

  // Read-only DOM sentiment sampler for Day-1 Protocol Spike check (g).
  // Strictly passive: queries read-only textContent at <= 0.5 Hz, never mutates DOM.
  let lastSentimentDigest = "";
  function sampleReadOnlySentimentDOM() {
    try {
      if (!document || !document.body) {
        return;
      }
      const selectors = [
        "[class*='sentiment']",
        "[class*='mood']",
        "[class*='traders-mood']",
        "[class*='deal-bar']",
        "[data-sentiment]",
      ];
      const matches = [];
      for (let i = 0; i < selectors.length; i++) {
        const nodes = document.querySelectorAll(selectors[i]);
        for (let j = 0; j < nodes.length && matches.length < 4; j++) {
          const text = (nodes[j].textContent || "").trim().replace(/\s+/g, " ");
          if (text.length > 0 && text.length <= 120) {
            matches.push({
              selector: selectors[i],
              text: text,
            });
          }
        }
      }
      if (matches.length > 0) {
        const digest = JSON.stringify(matches);
        if (digest !== lastSentimentDigest) {
          lastSentimentDigest = digest;
          postTelemetry({
            kind: "dom_sentiment_probe",
            eventTag: "dom_sentiment",
            payload: digest,
            monotonicSec: monotonicSeconds(),
            epochMs: Date.now(),
          });
        }
      }
    } catch (_) {
      // Read-only probe must never throw into host page.
    }
  }

  // Throttle passive DOM sentiment check to once every 2.5 seconds (0.4 Hz).
  if (typeof window.setInterval === "function") {
    window.setInterval(sampleReadOnlySentimentDOM, 2500);
  }

  postTelemetry({
    kind: "sniffer_ready",
    eventTag: "sniffer_ready",
    url: String(window.location ? window.location.href : ""),
    monotonicSec: monotonicSeconds(),
    epochMs: Date.now(),
  });
})();
