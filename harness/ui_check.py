#!/usr/bin/env python3
"""Mobiler UI-Check für Transcribee (Playwright/Chromium).

Prüft die Web-UI (Upstream-Image von bugbakery/transcribee) bei
320 / 360 / 375 / 390 / 414 / 430 px:
  - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
  - Eingabefelder sichtbar ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
  - keine sichtbaren Überläufer außerhalb gekapselter Scroller
  - Login-Seite (und mit ADMIN_USER/ADMIN_PASSWORD: Startseite + /new)
  - CSS-Härtung (overflow-x / overscroll-behavior-x) wird als Info berichtet
    – die UI ist ein Upstream-Image und wird nicht gepatcht.

Usage:
  BASE_URL=http://10.120.1.150:8793 SHOTS_DIR=/tmp/transcribee-shots \
    ADMIN_USER=admin ADMIN_PASSWORD=... python3 harness/ui_check.py
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8793").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
ADMIN_USER = os.environ.get("ADMIN_USER", "")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")
WIDTHS = [320, 360, 375, 390, 414, 430]
HEIGHT = 844

CHECK_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body.scrollWidth,
    scrollX: 0,
    htmlOverflowX: getComputedStyle(de).overflowX,
    htmlOverscrollX: getComputedStyle(de).overscrollBehaviorX,
    smallInputs: [],
    overflowing: [],
  };
  window.scrollTo(200, 0);
  out.scrollX = window.scrollX;

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width <= 2 || r.height <= 2) return false;
    const cs = getComputedStyle(el);
    if ((el.className || "").toString().includes("sr-only")) return false;
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };

  for (const el of document.querySelectorAll("input, select, textarea")) {
    if (!visible(el)) continue;
    if (["checkbox", "radio", "hidden", "file"].includes((el.type || "").toLowerCase())) continue;
    const fs = parseFloat(getComputedStyle(el).fontSize);
    if (fs < 16) out.smallInputs.push({type: el.type, fontSize: fs});
  }

  const inScroller = (el) => {
    let p = el.parentElement;
    while (p && p !== body) {
      const cs = getComputedStyle(p);
      if (["auto", "scroll"].includes(cs.overflowX) && p.scrollWidth > p.clientWidth + 1) return true;
      p = p.parentElement;
    }
    return false;
  };

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.right > iw + 0.5 || r.left < -0.5) {
      if (!inScroller(el)) {
        out.overflowing.push({
          tag: el.tagName,
          cls: (el.className || "").toString().slice(0, 60),
          text: (el.textContent || "").trim().slice(0, 40),
          left: Math.round(r.left),
          right: Math.round(r.right),
        });
      }
    }
  }
  return out;
}
"""


def check_page(page, name, errors, report):
    for width in WIDTHS:
        page.set_viewport_size({"width": width, "height": HEIGHT})
        page.wait_for_timeout(200)
        res = page.evaluate(CHECK_JS)
        problems = []
        notes = []
        if res["scrollWidth"] > width + 1 or res["bodyScrollWidth"] > width + 1:
            problems.append(
                f"horizontal overflow: doc={res['scrollWidth']} body={res['bodyScrollWidth']} (vw={width})"
            )
        if res["scrollX"] != 0:
            problems.append(f"scrollX={res['scrollX']}")
        if res["smallInputs"]:
            problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
        if res["overflowing"]:
            problems.append(f"overflowing: {res['overflowing'][:5]}")
        if res["htmlOverflowX"] != "clip":
            notes.append(f"html overflow-x={res['htmlOverflowX']}")
        if res["htmlOverscrollX"] != "none":
            notes.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
        line = f"[{'OK  ' if not problems else 'FAIL'}] {name} @ {width}px"
        if notes:
            line += " (Info: " + ", ".join(notes) + ")"
        if problems:
            line += " :: " + " | ".join(problems)
            errors.append(f"{name}@{width}: " + " | ".join(problems))
        report.append(line)


def screenshot(page, name, width=390, height=HEIGHT):
    if not SHOTS:
        return
    Path(SHOTS).mkdir(parents=True, exist_ok=True)
    page.set_viewport_size({"width": width, "height": height})
    page.wait_for_timeout(250)
    page.screenshot(path=str(Path(SHOTS) / f"{name}-{width}.png"), full_page=True)


def main() -> int:
    errors: list[str] = []
    report: list[str] = []
    console_errors: list[str] = []
    with sync_playwright() as p:
        browser = p.chromium.launch()
        mctx = browser.new_context(
            viewport={"width": 390, "height": HEIGHT},
            is_mobile=True,
            has_touch=True,
            device_scale_factor=3,
        )
        page = mctx.new_page()
        page.on("pageerror", lambda e: console_errors.append(f"pageerror: {e}"))

        # ── Login-Seite ────────────────────────────────────────────────────
        resp = page.goto(BASE + "/login", wait_until="networkidle", timeout=60000)
        print(f"Login: URL={page.url} Status={resp.status if resp else '?'} Titel={page.title()!r}")
        if resp is not None and resp.status >= 400:
            errors.append(f"Login HTTP {resp.status}")
        page.wait_for_timeout(500)
        body_text = page.locator("body").inner_text(timeout=10000)
        if "transcribee login" not in body_text.lower():
            errors.append("Login-Seite rendert nicht den erwarteten Inhalt")
        screenshot(page, "login")
        check_page(page, "login", errors, report)

        # ── Eingeloggte Seiten (optional, wenn Zugangsdaten gesetzt) ──────
        if ADMIN_USER and ADMIN_PASSWORD:
            inputs = page.locator("input")
            if inputs.count() >= 2:
                inputs.nth(0).fill(ADMIN_USER)
                inputs.nth(1).fill(ADMIN_PASSWORD)
                page.get_by_role("button", name="Login").click()
                try:
                    page.wait_for_url(lambda u: "/login" not in u, timeout=30000)
                except Exception:
                    page.wait_for_timeout(2000)
                page.wait_for_load_state("networkidle")
                print(f"Home: URL={page.url} Titel={page.title()!r}")
                if "/login" in page.url:
                    errors.append("Login mit ADMIN_USER/ADMIN_PASSWORD fehlgeschlagen")
                else:
                    screenshot(page, "home")
                    check_page(page, "home", errors, report)
                    resp = page.goto(BASE + "/new", wait_until="networkidle", timeout=60000)
                    print(f"Neu: URL={page.url} Status={resp.status if resp else '?'} Titel={page.title()!r}")
                    if resp is not None and resp.status >= 400:
                        errors.append(f"/new HTTP {resp.status}")
                    page.wait_for_timeout(500)
                    screenshot(page, "new")
                    check_page(page, "new", errors, report)

        mctx.close()
        browser.close()

    for line in report:
        print(line)
    if console_errors:
        print("Page-Errors:")
        for e in console_errors[:10]:
            print("  -", e)
        errors.append(f"{len(console_errors)} Page-Errors")
    print("─" * 60)
    if errors:
        print(f"❌ UI-Check: {len(errors)} Problem(e)")
        for e in errors:
            print("  -", e)
        return 1
    print(f"✅ UI-Check: 0 Probleme bei {', '.join(str(w) for w in WIDTHS)} px")
    return 0


if __name__ == "__main__":
    sys.exit(main())
