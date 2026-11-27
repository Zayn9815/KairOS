// Kairos — Semantic Asset Switch Helper (WKContentWorld.defaultClient)
//
// STRICT NON-AUTO-TRADING FIREWALL:
// - Invoked ONLY when the user manually taps a Watchlist alert card to inspect/switch chart.
// - ONLY interacts with the asset-picker tab and search input to switch chart symbol
//   (distinguishing "EUR/USD (OTC)" from "EUR/USD").
// - NEVER touches Call/Put buttons, stake inputs, expiry controls, or order WebSocket frames.

(async function kairosSwitchAsset(targetDisplayName, targetSymbol, addButtonSelector, searchInputSelector) {
  "use strict";

  function sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }

  function normalizeLabel(text) {
    return (text || "").replace(/\s+/g, " ").trim().toLowerCase();
  }

  const wantedDisplay = normalizeLabel(targetDisplayName);
  const wantedIsOTC = wantedDisplay.includes("otc") || normalizeLabel(targetSymbol).includes("_otc");

  const addBtn = document.querySelector(addButtonSelector);
  if (addBtn) {
    addBtn.click();
    await sleep(220);
  }

  const searchInput = document.querySelector(searchInputSelector);
  if (searchInput) {
    const query = targetDisplayName.replace(/\s*\(OTC\)\s*/i, "").trim();
    const nativeSetter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
    if (nativeSetter) {
      nativeSetter.call(searchInput, query);
    } else {
      searchInput.value = query;
    }
    searchInput.dispatchEvent(new Event("input", { bubbles: true }));
    await sleep(260);
  }

  const candidates = Array.from(
    document.querySelectorAll("[class*='asset-select__item'], [class*='assets-table__item'], tr, li")
  );
  for (const el of candidates) {
    const txt = normalizeLabel(el.textContent);
    if (!txt || txt.length > 90) continue;
    const isRowOTC = txt.includes("otc");
    if (isRowOTC !== wantedIsOTC) continue;
    const baseNeedle = wantedDisplay.replace(/\s*\(otc\)\s*/g, "").trim();
    if (txt.includes(baseNeedle)) {
      el.click();
      return { switched: true, matched: txt };
    }
  }

  return { switched: false, reason: "Matching asset row not found" };
});
