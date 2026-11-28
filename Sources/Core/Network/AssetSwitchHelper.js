// KairOS v2.1 — Client-World DOM Observer, Asset Switcher & Fallback Scroll-Back
// Injected strictly into WKContentWorld.defaultClient (.atDocumentEnd, forMainFrameOnly: true).
// Zero globals are exposed to Quotex / Cloudflare in WKContentWorld.page.
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - Never touches Call/Put buttons, stake inputs, expiry controls, or order frames.
// - Asset switching runs ONLY on explicit user tap.
// - Scroll-back is strictly a touch-first fallback gated behind active history/load failure
//   and yields immediately on any trusted user touchstart/touchmove/visibilitychange event.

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

  function readControlValue(el) {
    if (!el) return null;
    const tag = (el.tagName || "").toUpperCase();
    if (tag === "INPUT" || tag === "TEXTAREA") {
      const v = typeof el.value === "string" ? el.value.trim().replace(/\s+/g, " ") : "";
      if (v.length > 0 && v.length <= 120) return v;
    }
    if (typeof el.getAttribute === "function") {
      const attrVal = el.getAttribute("value");
      if (attrVal && attrVal.trim().length > 0 && attrVal.trim().length <= 120) {
        return attrVal.trim().replace(/\s+/g, " ");
      }
      const ariaVal = el.getAttribute("aria-valuenow");
      if (ariaVal && ariaVal.trim().length > 0 && ariaVal.trim().length <= 120) {
        return ariaVal.trim().replace(/\s+/g, " ");
      }
    }
    const txt = (el.textContent || "").trim().replace(/\s+/g, " ");
    if (txt.length > 0 && txt.length <= 120) {
      return txt;
    }
    return null;
  }

  function queryFirstValue(selectors, root) {
    const scope = root || document;
    for (let i = 0; i < selectors.length; i++) {
      try {
        const el = scope.querySelector(selectors[i]);
        const val = readControlValue(el);
        if (val) return val;
      } catch (_) {}
    }
    return null;
  }

  // MARK: - 3-Tier Canonical Symbol Mapper

  const TIER1_EXACT_OVERRIDES = {
    "usd/brl (otc)": "BRLUSD_otc",
    "usd/brl": "BRLUSD",
    "bitcoin (otc)": "BTCUSD_otc",
    "bitcoin": "BTCUSD",
    "ethereum (otc)": "ETHUSD_otc",
    "ethereum": "ETHUSD",
    "litecoin (otc)": "LTCUSD_otc",
    "litecoin": "LTCUSD",
    "ripple (otc)": "XRPUSD_otc",
    "ripple": "XRPUSD",
    "gold (otc)": "XAUUSD_otc",
    "gold": "XAUUSD",
    "silver (otc)": "XAGUSD_otc",
    "silver": "XAGUSD",
    "uscrude (otc)": "USCrude_otc",
    "uscrude": "USCrude",
    "crude oil (otc)": "USCrude_otc",
    "crude oil": "USCrude",
    "ukbrent (otc)": "UKBrent_otc",
    "ukbrent": "UKBrent",
    "brent (otc)": "UKBrent_otc",
    "brent": "UKBrent",
    "dow jones (otc)": "US30_otc",
    "dow jones": "US30",
    "nasdaq (otc)": "NAS100_otc",
    "nasdaq": "NAS100",
    "nasdaq 100 (otc)": "NAS100_otc",
    "nasdaq 100": "NAS100",
    "s&p 500 (otc)": "SPX500_otc",
    "s&p 500": "SPX500",
    "ftse 100 (otc)": "UK100_otc",
    "ftse 100": "UK100",
    "dax (otc)": "GER40_otc",
    "dax": "GER40",
    "apple (otc)": "AAPL_otc",
    "apple": "AAPL",
    "microsoft (otc)": "MSFT_otc",
    "microsoft": "MSFT",
    "tesla (otc)": "TSLA_otc",
    "tesla": "TSLA",
    "amazon (otc)": "AMZN_otc",
    "amazon": "AMZN",
    "google (otc)": "GOOGL_otc",
    "google": "GOOGL",
    "meta (otc)": "META_otc",
    "meta": "META",
    "facebook (otc)": "FB_otc",
    "facebook": "FB",
    "netflix (otc)": "NFLX_otc",
    "netflix": "NFLX",
    "nvidia (otc)": "NVDA_otc",
    "nvidia": "NVDA",
    "boeing (otc)": "BA_otc",
    "boeing": "BA",
    "intel (otc)": "INTC_otc",
    "intel": "INTC",
    "johnson & johnson (otc)": "JNJ_otc",
    "johnson & johnson": "JNJ",
    "mcdonald's (otc)": "MCD_otc",
    "mcdonald's": "MCD",
    "pfizer (otc)": "PFE_otc",
    "pfizer": "PFE",
    "american express (otc)": "AXP_otc",
    "american express": "AXP",
    "visa (otc)": "V_otc",
    "visa": "V",
  };

  function mapCanonicalSymbol(rawLabel) {
    if (!rawLabel || typeof rawLabel !== "string") return null;
    const cleaned = rawLabel.replace(/\s+/g, " ").trim();
    if (!cleaned) return null;

    // Tier 1: Exact known asset overrides
    const low = cleaned.toLowerCase();
    if (TIER1_EXACT_OVERRIDES[low]) {
      return TIER1_EXACT_OVERRIDES[low];
    }

    const isOTC = /\(\s*otc\s*\)/i.test(cleaned) || /_otc$/i.test(cleaned) || /\botc\b/i.test(cleaned);
    const strippedBase = cleaned
      .replace(/\(\s*otc\s*\)/gi, "")
      .replace(/_otc$/gi, "")
      .replace(/\botc\b/gi, "")
      .trim();

    // Tier 2: Algorithmic FX pair normalizer (e.g. "EUR/USD (OTC)" -> "EURUSD_otc")
    const fxMatch = strippedBase.match(/^([A-Za-z]{3})\s*[\/\- ]\s*([A-Za-z]{3})$/);
    if (fxMatch) {
      const pair = (fxMatch[1] + fxMatch[2]).toUpperCase();
      return isOTC ? pair + "_otc" : pair;
    }

    // Tier 3: Sanitized uppercase fallback preserving "_otc"
    const sanitized = strippedBase.replace(/[^A-Za-z0-9]/g, "").toUpperCase();
    if (!sanitized) return null;
    return isOTC ? sanitized + "_otc" : sanitized;
  }

  function parsePayoutPct(text) {
    if (!text) return null;
    const match = String(text).match(/(\d{1,3}(?:[.,]\d{1,2})?)\s*%/);
    if (!match) return null;
    const normalized = match[1].replace(",", ".");
    const val = parseFloat(normalized);
    if (!Number.isFinite(val) || val < 1 || val > 100) return null;
    return val;
  }

  function parseTimeframeSeconds(text) {
    if (!text) return null;
    const m = String(text).trim().match(/^(\d{1,2})\s*([smhdSMHD])$/);
    if (!m) return null;
    const qty = parseInt(m[1], 10);
    if (!Number.isFinite(qty) || qty <= 0) return null;
    const unit = m[2].toLowerCase();
    if (unit === "s") return qty;
    if (unit === "m") return qty * 60;
    if (unit === "h") return qty * 3600;
    if (unit === "d") return qty * 86400;
    return null;
  }

  function parseDurationSeconds(expiryText, expiryMode) {
    if (!expiryText) return null;
    const trimmed = expiryText.trim();
    const hms = trimmed.match(/^(\d{1,2}):(\d{2}):(\d{2})$/);
    if (hms) {
      const h = parseInt(hms[1], 10);
      const m = parseInt(hms[2], 10);
      const s = parseInt(hms[3], 10);
      const total = h * 3600 + m * 60 + s;
      return total > 0 ? total : null;
    }
    if (expiryMode === "timer") {
      const ms = trimmed.match(/^(\d{1,2}):(\d{2})$/);
      if (ms) {
        const m = parseInt(ms[1], 10);
        const s = parseInt(ms[2], 10);
        const total = m * 60 + s;
        return total > 0 ? total : null;
      }
    }
    return parseTimeframeSeconds(trimmed);
  }

  function parseDomLivePrice(text) {
    if (!text || typeof text !== "string") return null;
    const trimmed = text.trim();
    // Reject percentages, MM:SS timers, and currency balances
    if (trimmed.includes("%") || trimmed.includes(":")) return null;
    if (/[$€£¥₹₽]/.test(trimmed)) return null;
    if (!/^\d+(?:[.,]\d+)?$/.test(trimmed.replace(/\s+/g, ""))) return null;
    const normalized = trimmed.replace(/\s+/g, "").replace(",", ".");
    const val = parseFloat(normalized);
    if (!Number.isFinite(val) || val <= 0) return null;
    return val;
  }

  function parseCandleCountdownSec(text) {
    if (!text || typeof text !== "string") return null;
    const trimmed = text.trim();
    const mmss = trimmed.match(/^(\d{1,2}):(\d{2})$/);
    if (mmss) {
      const total = parseInt(mmss[1], 10) * 60 + parseInt(mmss[2], 10);
      return total >= 0 && total <= 3600 ? total : null;
    }
    const secOnly = trimmed.match(/^(\d{1,2})s$/i);
    if (secOnly) {
      const s = parseInt(secOnly[1], 10);
      return s >= 0 && s <= 60 ? s : null;
    }
    return null;
  }

  function parseValidatedSentimentCallRatio(text) {
    if (!text || typeof text !== "string") return null;
    const matches = Array.from(text.matchAll(/(\d{1,3}(?:[.,]\d{1,2})?)\s*%/g));
    if (matches.length < 2) return null;
    const buyPct = parseFloat(matches[0][1].replace(",", "."));
    const sellPct = parseFloat(matches[1][1].replace(",", "."));
    if (!Number.isFinite(buyPct) || !Number.isFinite(sellPct)) return null;
    if (buyPct < 0 || buyPct > 100 || sellPct < 0 || sellPct > 100) return null;
    const sum = buyPct + sellPct;
    if (sum < 95 || sum > 105) return null;
    return buyPct / 100.0;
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

      if (root) {
        observer.observe(root, { childList: true, subtree: true, characterData: true });
      } else {
        clearTimeout(timer);
        resolve();
      }
    });
  }

  // MARK: - 1. Scoped Asset Switcher (Zero document fallback, Zero bare tr/li clicks)

  async function switchAsset(targetDisplayName, targetSymbol, addButtonSelector, searchInputSelector) {
    const wantedDisplay = normalizeLabel(targetDisplayName);
    const wantedIsOTC =
      wantedDisplay.includes("otc") || normalizeLabel(targetSymbol).includes("_otc");

    const addBtn = document.querySelector(addButtonSelector);
    if (addBtn) {
      addBtn.click();
    }

    const searchInput = await waitForElement(searchInputSelector, 900, document);
    if (!searchInput) {
      return { switched: false, reason: "Asset search popover did not open" };
    }

    const popoverRoot =
      searchInput.closest(
        "[class*='asset-select__dropdown'], [class*='assets-table'], [class*='popover'], [class*='modal'], [class*='dropdown'], [role='dialog']"
      ) || searchInput.parentElement?.parentElement;

    if (!popoverRoot || popoverRoot === document || popoverRoot === document.body) {
      return { switched: false, reason: "Scoped asset popover container not found" };
    }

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

    // Strictly scoped asset-list rows only (no bare tr/li clicks)
    const itemSelector =
      "[class*='asset-select__item'], [class*='assets-table__item'], [class*='asset-row'], [role='option']";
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

  // MARK: - 2. Scoped Leading+Trailing Throttled Read-Only DOM Observer

  let lastDomSnapshot = null;
  let lastThrottleEmitMs = 0;
  let trailingTimer = null;
  let attachedObservers = [];
  const THROTTLE_MS = 300;
  const VISIBLE_POLL_MS = 1500;

  function shallowEqualSnapshot(a, b) {
    if (a === b) return true;
    if (!a || !b) return false;
    const keysA = Object.keys(a);
    const keysB = Object.keys(b);
    if (keysA.length !== keysB.length) return false;
    for (let i = 0; i < keysA.length; i++) {
      const k = keysA[i];
      if (a[k] !== b[k]) return false;
    }
    return true;
  }

  function sampleDomState() {
    try {
      if (!document || !document.body) return;

      // Active asset & canonical symbol
      const assetLabel = queryFirstValue([
        "[class*='tab__label'][class*='active']",
        "[class*='tab'][class*='active'] [class*='label']",
        "[class*='asset-select__button']",
        "[class*='current-asset']",
        "[data-testid*='asset']",
      ]);
      const symbol = mapCanonicalSymbol(assetLabel);

      // Payout (supports decimal percentages e.g. 87.5%)
      const payoutText = queryFirstValue([
        "[class*='profit'][class*='percent']",
        "[class*='payout']",
        "[class*='tab__payout']",
      ]);
      const payoutPct = parsePayoutPct(payoutText);

      // Separate chart timeframe from deal expiry
      const chartTimeframeText = queryFirstValue([
        "[class*='timeframe'] [class*='active']",
        "[class*='chart-timeframe']",
        "[class*='trading-chart-settings__item--timeframe']",
        "[data-testid*='timeframe']",
      ]);
      const chartTimeframeSec = parseTimeframeSeconds(chartTimeframeText);

      const expiryText = queryFirstValue([
        "[class*='section-deal__time'] input",
        "[class*='expiration'] input",
        "[class*='expiration'] [class*='value']",
        "[class*='section-deal__time'] [class*='value']",
        "[class*='section-deal__time']",
      ]);
      let expiryMode = null;
      if (expiryText) {
        if (/^\d{1,2}:\d{2}:\d{2}$/.test(expiryText)) {
          expiryMode = "timer";
        } else if (/^\d{1,2}:\d{2}$/.test(expiryText)) {
          expiryMode = "time";
        }
      }
      const durationSec = parseDurationSeconds(expiryText, expiryMode);

      // Live price from chart ticker (rejecting %, timers, currency balances)
      const rawPriceText = queryFirstValue([
        "[class*='chart-price']",
        "[class*='current-price']",
        "[class*='quote-price']",
        "[class*='ticker-price']",
      ]);
      const domLivePrice = parseDomLivePrice(rawPriceText);

      // Candle close countdown (if displayed on chart)
      const rawCountdownText = queryFirstValue([
        "[class*='candle-timer']",
        "[class*='bar-countdown']",
        "[class*='chart-countdown']",
      ]);
      const candleCountdownSec = parseCandleCountdownSec(rawCountdownText);

      // Account mode & balance
      const balanceText = queryFirstValue([
        "[class*='usermenu__info-balance']",
        "[class*='header__balance']",
        "[class*='balance']",
      ]);
      const accountLabel = queryFirstValue([
        "[class*='usermenu__info-name']",
        "[class*='account-type']",
      ]);
      let isDemo = null;
      if (accountLabel) {
        const low = accountLabel.toLowerCase();
        if (low.includes("demo")) isDemo = true;
        else if (low.includes("live") || low.includes("real")) isDemo = false;
      }

      // Validated Buy/Sell sentiment (95 <= buyPct + sellPct <= 105) folded into dom_state
      const sentimentText = queryFirstValue([
        "[class*='traders-mood']",
        "[class*='sentiment']",
        "[class*='mood']",
        "[class*='deal-bar']",
        "[data-sentiment]",
      ]);
      const crowdCallRatio = parseValidatedSentimentCallRatio(sentimentText);

      const snapshot = {
        symbol: symbol,
        assetLabel: assetLabel,
        payoutPct: payoutPct,
        chartTimeframeText: chartTimeframeText,
        chartTimeframeSec: chartTimeframeSec,
        expiryMode: expiryMode,
        expiryText: expiryText,
        durationSec: durationSec,
        domLivePrice: domLivePrice,
        candleCountdownSec: candleCountdownSec,
        isDemo: isDemo,
        balanceText: balanceText,
        crowdCallRatio: crowdCallRatio,
      };

      if (!shallowEqualSnapshot(snapshot, lastDomSnapshot)) {
        lastDomSnapshot = snapshot;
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

  function scheduleThrottledDomSample() {
    const now = Date.now();
    const elapsed = now - lastThrottleEmitMs;
    if (elapsed >= THROTTLE_MS) {
      if (trailingTimer !== null) {
        clearTimeout(trailingTimer);
        trailingTimer = null;
      }
      lastThrottleEmitMs = now;
      sampleDomState();
    } else if (trailingTimer === null) {
      trailingTimer = setTimeout(function () {
        trailingTimer = null;
        lastThrottleEmitMs = Date.now();
        sampleDomState();
      }, THROTTLE_MS - elapsed);
    }
  }

  function attachScopedObservers() {
    for (let i = 0; i < attachedObservers.length; i++) {
      try {
        attachedObservers[i].disconnect();
      } catch (_) {}
    }
    attachedObservers = [];

    const containerSelectors = [
      "[class*='tab']",
      "[class*='asset-select']",
      "[class*='section-deal']",
      "[class*='deal-panel']",
      "[class*='trading-chart-settings']",
      "[class*='chart-toolbar']",
      "[class*='header']",
    ];

    const roots = [];
    for (let i = 0; i < containerSelectors.length; i++) {
      try {
        const el = document.querySelector(containerSelectors[i]);
        if (el && roots.indexOf(el) === -1) {
          roots.push(el);
        }
      } catch (_) {}
    }

    if (roots.length > 0) {
      for (let i = 0; i < roots.length; i++) {
        const obs = new MutationObserver(scheduleThrottledDomSample);
        obs.observe(roots[i], {
          childList: true,
          subtree: true,
          characterData: true,
          attributes: true,
          attributeFilter: ["value", "aria-valuenow", "class"],
        });
        attachedObservers.push(obs);
      }
    }
  }

  if (document && document.body) {
    setTimeout(function () {
      attachScopedObservers();
      sampleDomState();
    }, 400);

    setInterval(function () {
      if (document.visibilityState === "visible") {
        if (attachedObservers.length === 0) {
          attachScopedObservers();
        }
        sampleDomState();
      }
    }, VISIBLE_POLL_MS);
  }

  // MARK: - 3. Touch-First Fallback Scroll-Back (Strictly Gated Behind history/load Failure)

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
      if (proto === "touch" && typeof TouchEvent === "function") {
        canvas.dispatchEvent(
          new TouchEvent("touchcancel", {
            bubbles: true,
            cancelable: true,
            touches: [],
            targetTouches: [],
            changedTouches: [],
          })
        );
      } else if (proto === "pointer" && typeof PointerEvent === "function") {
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
      }
    } catch (_) {}

    scrollState.activeProtocol = null;
    scrollState.activeCanvas = null;
  }

  function abortScrollback(reason) {
    if (!scrollState.active) return;
    scrollState.abortedByUser = true;
    scrollState.active = false;
    scrollState.runToken += 1;
    dispatchCancelForActiveProtocol();
    const cooldownMs = 5000 + Math.floor(Math.random() * 3000);
    scrollState.cooldownUntilMs = Date.now() + cooldownMs;
    emitScrollbackStatus("aborted_by_user", reason || "User interacted with chart");
  }

  function handleTrustedUserInput(event) {
    if (!event || event.isTrusted !== true) return;
    abortScrollback("User interacted with chart");
  }

  ["touchstart", "touchmove", "pointerdown"].forEach(function (type) {
    window.addEventListener(type, handleTrustedUserInput, { capture: true, passive: true });
  });

  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState !== "visible") {
      abortScrollback("Tab backgrounded");
    }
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

  async function dispatchTouchFirstPan(canvas, rect, protocol, runToken) {
    const startX = rect.left + rect.width * 0.24;
    const endX = rect.left + rect.width * 0.78;
    const baseY = rect.top + rect.height * 0.50;
    const steps = 9 + Math.floor(Math.random() * 6);

    scrollState.activeProtocol = protocol;
    scrollState.activeCanvas = canvas;
    scrollState.lastX = startX;
    scrollState.lastY = baseY;

    function isAborted() {
      return (
        !scrollState.active ||
        scrollState.abortedByUser ||
        scrollState.runToken !== runToken ||
        document.visibilityState !== "visible"
      );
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
        const y = baseY + (Math.random() * 6 - 3);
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

    return false;
  }

  async function startScrollback(targetBars, initialLoadedBars) {
    if (document.visibilityState !== "visible") {
      emitScrollbackStatus("manual_required", "Page not visible");
      return { started: false, reason: "hidden" };
    }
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

    const protocols = ["touch", "pointer"];
    let protoIdx = 0;
    let unchangedBursts = 0;
    const startMs = Date.now();
    const maxDurationMs = 15000;
    const maxBursts = 10;

    emitScrollbackStatus("running", "Fallback chart pan started");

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

      const dispatched = await dispatchTouchFirstPan(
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

      const waitMs = 600 + Math.floor(Math.random() * 300);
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
