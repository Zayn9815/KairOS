// Kairos v2 — Client-World DOM Observer, Asset Switcher & Auto Scroll-Back
// Injected strictly into WKContentWorld.defaultClient (.atDocumentEnd, forMainFrameOnly: true).
// Zero globals are exposed to Quotex / Cloudflare in WKContentWorld.page.
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - Never touches Call/Put buttons, stake inputs, expiry controls, or order frames.
// - Asset switching runs ONLY on explicit user tap.
// - Scroll-back runs strictly as passive chart pan/zoom on the largest chart <canvas>
//   and immediately yields on any trusted user pointer/touch/mouse/wheel event.

(function () {
  "use strict";

  if (window.__kairosClientHelperInstalled === true) {
    return;
  }
  window.__kairosClientHelperInstalled = true;

  let clientSeq = 1000000;

  function monotonicSeconds() {
    if (typeof performance !== "undefined" && typeof performance.now === "function") {
      return performance.now() / 1000.0;
    }
    return Date.now() / 1000.0;
  }

  function postClientEnvelope(kind, payload) {
    try {
      const webkit = window.webkit;
      if (
        webkit &&
        webkit.messageHandlers &&
        webkit.messageHandlers.qxTelemetry
      ) {
        webkit.messageHandlers.qxTelemetry.postMessage({
          v: 2,
          kind: kind,
          seq: ++clientSeq,
          sentAtMs: Date.now(),
          socketId: 0,
          payload: payload,
        });
      }
    } catch (_) {
      // Ignore if native message handler is detached.
    }
  }

  function normalizeLabel(text) {
    return (text || "").replace(/\s+/g, " ").trim().toLowerCase();
  }

  function sleep(ms) {
    return new Promise(function (resolve) {
      setTimeout(resolve, ms);
    });
  }

  function waitForElement(selector, timeoutMs, root) {
    const scope = root || document;
    const existing = scope.querySelector(selector);
    if (existing) {
      return Promise.resolve(existing);
    }
    return new Promise(function (resolve) {
      let settled = false;
      const timer = setTimeout(function () {
        if (!settled) {
          settled = true;
          observer.disconnect();
          resolve(scope.querySelector(selector));
        }
      }, timeoutMs);

      const observer = new MutationObserver(function () {
        const found = scope.querySelector(selector);
        if (found && !settled) {
          settled = true;
          clearTimeout(timer);
          observer.disconnect();
          resolve(found);
        }
      });

      const target = root || document.body || document.documentElement;
      if (target) {
        observer.observe(target, { childList: true, subtree: true });
      }
    });
  }

  function waitForDomChange(root, timeoutMs) {
    return new Promise(function (resolve) {
      let settled = false;
      const timer = setTimeout(function () {
        if (!settled) {
          settled = true;
          observer.disconnect();
          resolve();
        }
      }, timeoutMs);

      const observer = new MutationObserver(function () {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          observer.disconnect();
          setTimeout(resolve, 40);
        }
      });

      const target = root || document.body || document.documentElement;
      if (target) {
        observer.observe(target, { childList: true, subtree: true, characterData: true });
      }
    });
  }

  // MARK: - 1. Bounded MutationObserver Asset Switcher

  async function switchAsset(targetDisplayName, targetSymbol, addButtonSelector, searchInputSelector) {
    const wantedDisplay = normalizeLabel(targetDisplayName);
    const wantedIsOTC =
      wantedDisplay.includes("otc") || normalizeLabel(targetSymbol).includes("_otc");

    const addBtn = document.querySelector(addButtonSelector);
    if (addBtn) {
      addBtn.click();
    }

    const searchInput = await waitForElement(searchInputSelector, 900, document);
    const popoverRoot =
      (searchInput &&
        (searchInput.closest(
          "[class*='asset-select__dropdown'], [class*='popover'], [class*='modal'], [class*='dropdown'], [role='dialog']"
        ) ||
          searchInput.parentElement?.parentElement)) ||
      document;

    if (searchInput) {
      const query = String(targetDisplayName || "")
        .replace(/\s*\(OTC\)\s*/i, "")
        .trim();
      const nativeSetter = Object.getOwnPropertyDescriptor(
        window.HTMLInputElement.prototype,
        "value"
      )?.set;
      if (nativeSetter) {
        nativeSetter.call(searchInput, query);
      } else {
        searchInput.value = query;
      }
      searchInput.dispatchEvent(new Event("input", { bubbles: true }));
      await waitForDomChange(popoverRoot, 450);
    }

    const itemSelector =
      "[class*='asset-select__item'], [class*='assets-table__item'], [role='option'], tr, li";
    const candidates = Array.from(popoverRoot.querySelectorAll(itemSelector));
    const baseNeedle = wantedDisplay.replace(/\s*\(otc\)\s*/g, "").trim();

    for (let i = 0; i < candidates.length; i++) {
      const el = candidates[i];
      const txt = normalizeLabel(el.textContent);
      if (!txt || txt.length > 90) continue;
      const isRowOTC = txt.includes("otc");
      if (isRowOTC !== wantedIsOTC) continue;
      if (baseNeedle && txt.includes(baseNeedle)) {
        el.click();
        return { switched: true, matched: txt };
      }
    }

    return { switched: false, reason: "Matching asset row not found" };
  }

  // MARK: - 2. 250ms-Debounced 3-Tier Read-Only DOM Observer

  let domDebounceTimer = null;
  let lastDomStateDigest = "";
  let lastSentimentDigest = "";

  function parseCallRatioFromText(text) {
    const matches = String(text || "").match(/(\d{1,3})\s*%/g);
    if (!matches || matches.length === 0) return null;
    const firstPct = parseInt(matches[0], 10);
    if (!Number.isFinite(firstPct) || firstPct < 0 || firstPct > 100) return null;
    return firstPct / 100.0;
  }

  function queryFirstText(selectors) {
    for (let i = 0; i < selectors.length; i++) {
      const el = document.querySelector(selectors[i]);
      if (el) {
        const txt = (el.textContent || "").trim().replace(/\s+/g, " ");
        if (txt.length > 0 && txt.length <= 120) {
          return txt;
        }
      }
    }
    return null;
  }

  function sampleDomState() {
    try {
      if (!document || !document.body) return;

      // Tier 1: Active asset & payout
      const assetLabel = queryFirstText([
        "[class*='tab__label'][class*='active']",
        "[class*='asset-select__button']",
        "[class*='current-asset']",
        "[data-testid*='asset']",
      ]);

      const payoutText = queryFirstText([
        "[class*='profit'][class*='percent']",
        "[class*='payout']",
        "[class*='tab__payout']",
      ]);
      let payoutPct = null;
      if (payoutText) {
        const pm = payoutText.match(/(\d{2,3})(?:\.\d+)?\s*%/);
        if (pm) {
          const val = parseFloat(pm[1]);
          if (Number.isFinite(val) && val >= 1 && val <= 100) {
            payoutPct = val;
          }
        }
      }

      // Tier 2: Expiry & account mode
      const expiryText = queryFirstText([
        "[class*='section-deal__time'] input",
        "[class*='expiration'] [class*='value']",
        "[class*='section-deal__time']",
      ]);
      let expiryMode = null;
      if (expiryText) {
        if (/^\d{2}:\d{2}:\d{2}$/.test(expiryText)) {
          expiryMode = "timer";
        } else if (/^\d{2}:\d{2}$/.test(expiryText)) {
          expiryMode = "time";
        }
      }

      const balanceText = queryFirstText([
        "[class*='usermenu__info-balance']",
        "[class*='header__balance']",
        "[class*='balance']",
      ]);
      const accountLabel = queryFirstText([
        "[class*='usermenu__info-name']",
        "[class*='account-type']",
      ]);
      let isDemo = null;
      if (accountLabel) {
        const low = accountLabel.toLowerCase();
        if (low.includes("demo")) isDemo = true;
        else if (low.includes("live") || low.includes("real")) isDemo = false;
      }

      // Tier 3: Read-only retail sentiment bar
      const sentimentText = queryFirstText([
        "[class*='traders-mood']",
        "[class*='sentiment']",
        "[class*='mood']",
        "[class*='deal-bar']",
        "[data-sentiment]",
      ]);
      const crowdCallRatio = sentimentText ? parseCallRatioFromText(sentimentText) : null;

      if (sentimentText && sentimentText !== lastSentimentDigest) {
        lastSentimentDigest = sentimentText;
        postClientEnvelope("dom_sentiment_probe", {
          eventTag: "dom_sentiment",
          text: sentimentText,
          crowdCallRatio: crowdCallRatio,
          assetLabel: assetLabel,
          monotonicSec: monotonicSeconds(),
          epochMs: Date.now(),
        });
      }

      const snapshot = {
        assetLabel: assetLabel,
        payoutPct: payoutPct,
        expiryMode: expiryMode,
        expiryText: expiryText,
        isDemo: isDemo,
        balanceText: balanceText,
        crowdCallRatio: crowdCallRatio,
      };
      const digest = JSON.stringify(snapshot);
      if (digest !== lastDomStateDigest) {
        lastDomStateDigest = digest;
        postClientEnvelope("dom_state", {
          eventTag: "dom_state",
          snapshot: snapshot,
          monotonicSec: monotonicSeconds(),
          epochMs: Date.now(),
        });
      }
    } catch (_) {
      // Never throw into host page.
    }
  }

  function scheduleDomSample() {
    if (domDebounceTimer !== null) {
      clearTimeout(domDebounceTimer);
    }
    domDebounceTimer = setTimeout(function () {
      domDebounceTimer = null;
      sampleDomState();
    }, 250);
  }

  if (document && document.body) {
    const domObserver = new MutationObserver(scheduleDomSample);
    domObserver.observe(document.body, {
      childList: true,
      subtree: true,
      characterData: true,
    });
    setTimeout(sampleDomState, 400);
  }

  // MARK: - 3. Single-Protocol Humanized Auto Scroll-Back Ladder

  const scrollState = {
    active: false,
    abortedByUser: false,
    cooldownUntilMs: 0,
    targetBars: 200,
    loadedBars: 0,
    oldestTs: Number.POSITIVE_INFINITY,
    activeProtocol: null,
    activeCanvas: null,
    lastX: 0,
    lastY: 0,
    runToken: 0,
  };

  function emitScrollbackStatus(status, detail) {
    postClientEnvelope("scrollback_status", {
      eventTag: "scrollback:" + status,
      status: status,
      detail: detail || "",
      loadedBars: scrollState.loadedBars,
      targetBars: scrollState.targetBars,
      monotonicSec: monotonicSeconds(),
      epochMs: Date.now(),
    });
  }

  function dispatchCancelForActiveProtocol() {
    const canvas = scrollState.activeCanvas;
    const proto = scrollState.activeProtocol;
    if (!canvas || !proto) return;

    try {
      if (proto === "pointer" && typeof PointerEvent === "function") {
        canvas.dispatchEvent(
          new PointerEvent("pointercancel", {
            bubbles: true,
            cancelable: true,
            pointerId: 1,
            pointerType: "touch",
            clientX: scrollState.lastX,
            clientY: scrollState.lastY,
          })
        );
      } else if (proto === "touch" && typeof TouchEvent === "function") {
        canvas.dispatchEvent(
          new TouchEvent("touchcancel", {
            bubbles: true,
            cancelable: true,
            touches: [],
            targetTouches: [],
            changedTouches: [],
          })
        );
      } else if (proto === "mouse" && typeof MouseEvent === "function") {
        canvas.dispatchEvent(
          new MouseEvent("mouseup", {
            bubbles: true,
            cancelable: true,
            button: 0,
            buttons: 0,
            clientX: scrollState.lastX,
            clientY: scrollState.lastY,
          })
        );
      }
    } catch (_) {}

    scrollState.activeProtocol = null;
    scrollState.activeCanvas = null;
  }

  function handleTrustedUserInput(event) {
    if (!event || event.isTrusted !== true) return;
    if (scrollState.active) {
      scrollState.abortedByUser = true;
      scrollState.active = false;
      scrollState.runToken += 1;
      dispatchCancelForActiveProtocol();
      const cooldownMs = 5000 + Math.floor(Math.random() * 3000); // 5-8s cooldown
      scrollState.cooldownUntilMs = Date.now() + cooldownMs;
      emitScrollbackStatus("aborted_by_user", "User interacted with chart");
    }
  }

  ["touchstart", "pointerdown", "mousedown", "wheel"].forEach(function (type) {
    window.addEventListener(type, handleTrustedUserInput, { capture: true, passive: true });
  });

  function findLargestChartCanvas() {
    const canvases = Array.from(document.querySelectorAll("canvas"));
    let best = null;
    let bestArea = 0;
    for (let i = 0; i < canvases.length; i++) {
      const c = canvases[i];
      const rect = c.getBoundingClientRect();
      if (rect.width > 200 && rect.height > 150) {
        const area = rect.width * rect.height;
        if (area > bestArea) {
          bestArea = area;
          best = { canvas: c, rect: rect };
        }
      }
    }
    return best;
  }

  async function dispatchSingleProtocolDrag(canvas, rect, protocol, runToken) {
    const startX = rect.left + rect.width * 0.24;
    const endX = rect.left + rect.width * 0.78;
    const baseY = rect.top + rect.height * 0.50;
    const steps = 9 + Math.floor(Math.random() * 6); // 9..14 steps

    scrollState.activeProtocol = protocol;
    scrollState.activeCanvas = canvas;
    scrollState.lastX = startX;
    scrollState.lastY = baseY;

    function isAborted() {
      return !scrollState.active || scrollState.abortedByUser || scrollState.runToken !== runToken;
    }

    if (protocol === "pointer") {
      if (typeof PointerEvent !== "function") return false;
      canvas.dispatchEvent(
        new PointerEvent("pointerdown", {
          bubbles: true,
          cancelable: true,
          isPrimary: true,
          pointerId: 1,
          pointerType: "touch",
          button: 0,
          buttons: 1,
          clientX: startX,
          clientY: baseY,
        })
      );
      for (let s = 1; s <= steps; s++) {
        if (isAborted()) return false;
        const t = s / steps;
        const x = startX + (endX - startX) * t;
        const y = baseY + (Math.random() * 6 - 3); // +-3px jitter
        scrollState.lastX = x;
        scrollState.lastY = y;
        canvas.dispatchEvent(
          new PointerEvent("pointermove", {
            bubbles: true,
            cancelable: true,
            isPrimary: true,
            pointerId: 1,
            pointerType: "touch",
            button: 0,
            buttons: 1,
            clientX: x,
            clientY: y,
          })
        );
        await sleep(16 + Math.floor(Math.random() * 14));
      }
      if (isAborted()) return false;
      canvas.dispatchEvent(
        new PointerEvent("pointerup", {
          bubbles: true,
          cancelable: true,
          isPrimary: true,
          pointerId: 1,
          pointerType: "touch",
          button: 0,
          buttons: 0,
          clientX: scrollState.lastX,
          clientY: scrollState.lastY,
        })
      );
      scrollState.activeProtocol = null;
      scrollState.activeCanvas = null;
      return true;
    }

    if (protocol === "touch") {
      if (typeof Touch !== "function" || typeof TouchEvent !== "function") return false;
      const makeTouch = function (x, y) {
        return new Touch({
          identifier: 1,
          target: canvas,
          clientX: x,
          clientY: y,
          pageX: x + window.scrollX,
          pageY: y + window.scrollY,
        });
      };
      const t0 = makeTouch(startX, baseY);
      canvas.dispatchEvent(
        new TouchEvent("touchstart", {
          bubbles: true,
          cancelable: true,
          touches: [t0],
          targetTouches: [t0],
          changedTouches: [t0],
        })
      );
      for (let s = 1; s <= steps; s++) {
        if (isAborted()) return false;
        const frac = s / steps;
        const x = startX + (endX - startX) * frac;
        const y = baseY + (Math.random() * 6 - 3);
        scrollState.lastX = x;
        scrollState.lastY = y;
        const tm = makeTouch(x, y);
        canvas.dispatchEvent(
          new TouchEvent("touchmove", {
            bubbles: true,
            cancelable: true,
            touches: [tm],
            targetTouches: [tm],
            changedTouches: [tm],
          })
        );
        await sleep(16 + Math.floor(Math.random() * 14));
      }
      if (isAborted()) return false;
      const te = makeTouch(scrollState.lastX, scrollState.lastY);
      canvas.dispatchEvent(
        new TouchEvent("touchend", {
          bubbles: true,
          cancelable: true,
          touches: [],
          targetTouches: [],
          changedTouches: [te],
        })
      );
      scrollState.activeProtocol = null;
      scrollState.activeCanvas = null;
      return true;
    }

    if (protocol === "mouse") {
      if (typeof MouseEvent !== "function") return false;
      canvas.dispatchEvent(
        new MouseEvent("mousedown", {
          bubbles: true,
          cancelable: true,
          button: 0,
          buttons: 1,
          clientX: startX,
          clientY: baseY,
        })
      );
      for (let s = 1; s <= steps; s++) {
        if (isAborted()) return false;
        const frac = s / steps;
        const x = startX + (endX - startX) * frac;
        const y = baseY + (Math.random() * 6 - 3);
        scrollState.lastX = x;
        scrollState.lastY = y;
        canvas.dispatchEvent(
          new MouseEvent("mousemove", {
            bubbles: true,
            cancelable: true,
            button: 0,
            buttons: 1,
            clientX: x,
            clientY: y,
          })
        );
        await sleep(16 + Math.floor(Math.random() * 14));
      }
      if (isAborted()) return false;
      canvas.dispatchEvent(
        new MouseEvent("mouseup", {
          bubbles: true,
          cancelable: true,
          button: 0,
          buttons: 0,
          clientX: scrollState.lastX,
          clientY: scrollState.lastY,
        })
      );
      scrollState.activeProtocol = null;
      scrollState.activeCanvas = null;
      return true;
    }

    return false;
  }

  function dispatchWheelZoomOutAssist(canvas, rect) {
    if (typeof WheelEvent !== "function") return;
    const cx = rect.left + rect.width * 0.50;
    const cy = rect.top + rect.height * 0.50;
    for (let i = 0; i < 2; i++) {
      canvas.dispatchEvent(
        new WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          clientX: cx,
          clientY: cy,
          deltaY: 160,
          deltaMode: 0,
        })
      );
    }
  }

  async function startScrollback(targetBars, initialLoadedBars) {
    const now = Date.now();
    if (now < scrollState.cooldownUntilMs) {
      emitScrollbackStatus("cooldown", "Waiting after user chart touch");
      return { started: false, reason: "cooldown" };
    }

    const found = findLargestChartCanvas();
    if (!found) {
      emitScrollbackStatus("manual_required", "Chart canvas not found");
      return { started: false, reason: "no_canvas" };
    }

    scrollState.runToken += 1;
    const token = scrollState.runToken;
    scrollState.active = true;
    scrollState.abortedByUser = false;
    scrollState.targetBars = Math.max(60, Number(targetBars) || 200);
    if (typeof initialLoadedBars === "number" && initialLoadedBars >= 0) {
      scrollState.loadedBars = initialLoadedBars;
    }

    const protocols = ["pointer", "touch", "mouse"];
    let protoIdx = 0;
    let unchangedBursts = 0;
    let wheelAssistUsed = false;
    const startMs = Date.now();
    const maxDurationMs = 15000;
    const maxBursts = 12;

    emitScrollbackStatus("running", "Auto scroll-back started");

    for (let burst = 1; burst <= maxBursts; burst++) {
      if (!scrollState.active || scrollState.runToken !== token) {
        return { started: true, status: "stopped" };
      }
      if (scrollState.loadedBars >= scrollState.targetBars) {
        scrollState.active = false;
        emitScrollbackStatus("completed", "History target reached");
        return { started: true, status: "completed" };
      }
      if (Date.now() - startMs >= maxDurationMs) {
        scrollState.active = false;
        emitScrollbackStatus("manual_required", "Scroll-back timeout reached");
        return { started: true, status: "manual_required" };
      }

      const currentCanvas = findLargestChartCanvas();
      if (!currentCanvas) {
        scrollState.active = false;
        emitScrollbackStatus("manual_required", "Chart canvas disappeared");
        return { started: true, status: "manual_required" };
      }

      const beforeBars = scrollState.loadedBars;
      const beforeOldest = scrollState.oldestTs;
      const proto = protocols[Math.min(protoIdx, protocols.length - 1)];

      const dispatched = await dispatchSingleProtocolDrag(
        currentCanvas.canvas,
        currentCanvas.rect,
        proto,
        token
      );
      if (!scrollState.active || scrollState.runToken !== token) {
        return { started: true, status: "aborted" };
      }

      if (!dispatched && protoIdx < protocols.length - 1) {
        protoIdx += 1;
        continue;
      }

      const waitMs = 600 + Math.floor(Math.random() * 300); // 600-900ms
      await sleep(waitMs);

      if (!scrollState.active || scrollState.runToken !== token) {
        return { started: true, status: "aborted" };
      }

      const progressed =
        scrollState.loadedBars > beforeBars || scrollState.oldestTs < beforeOldest;

      if (progressed) {
        unchangedBursts = 0;
        emitScrollbackStatus("progress", "Burst " + burst + " loaded " + scrollState.loadedBars + " bars");
      } else {
        unchangedBursts += 1;
        if (burst === 1 && !wheelAssistUsed) {
          wheelAssistUsed = true;
          dispatchWheelZoomOutAssist(currentCanvas.canvas, currentCanvas.rect);
          await sleep(450);
        }
        if (protoIdx < protocols.length - 1) {
          protoIdx += 1;
        }
        if (unchangedBursts >= 3) {
          scrollState.active = false;
          emitScrollbackStatus("manual_required", "No history loaded after 3 bursts");
          return { started: true, status: "manual_required" };
        }
      }
    }

    scrollState.active = false;
    if (scrollState.loadedBars >= scrollState.targetBars) {
      emitScrollbackStatus("completed", "History target reached");
      return { started: true, status: "completed" };
    }
    emitScrollbackStatus("manual_required", "Reached max scroll-back bursts");
    return { started: true, status: "manual_required" };
  }

  function stopScrollback() {
    scrollState.active = false;
    scrollState.runToken += 1;
    dispatchCancelForActiveProtocol();
  }

  function onHistoryProgress(count, oldestTs) {
    if (typeof count === "number" && Number.isFinite(count) && count >= 0) {
      scrollState.loadedBars = count;
    }
    if (typeof oldestTs === "number" && Number.isFinite(oldestTs) && oldestTs > 0) {
      if (oldestTs < scrollState.oldestTs) {
        scrollState.oldestTs = oldestTs;
      }
    }
    if (scrollState.active && scrollState.loadedBars >= scrollState.targetBars) {
      scrollState.active = false;
      scrollState.runToken += 1;
      emitScrollbackStatus("completed", "History target reached");
    }
  }

  function resetHistoryProgress() {
    scrollState.loadedBars = 0;
    scrollState.oldestTs = Number.POSITIVE_INFINITY;
  }

  window.__kairosClientHelper = {
    switchAsset: switchAsset,
    startScrollback: startScrollback,
    stopScrollback: stopScrollback,
    onHistoryProgress: onHistoryProgress,
    resetHistoryProgress: resetHistoryProgress,
    sampleDomState: sampleDomState,
  };
})();
