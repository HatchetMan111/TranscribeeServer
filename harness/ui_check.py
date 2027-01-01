#!/usr/bin/env python3
"""UI-, PWA- und Offline-Check für Transcribee (Playwright/Chromium).

Prüft die Live-Instanz gegen die proxmox-installer-Checkliste:
  - Mobile 320/360/375/390/414/430 px, Tablet/Desktop 768/1024/1280/1440/1920 px
    (kein horizontales Scrollen, Inputs ≥ 16 px, Touch-Ziele ≥ 40 px,
    keine Überläufer, sichtbarer Fokus bei Tastaturbedienung)
  - Routen: /login, /, /new, /about, /document/<id> (falls Demo-Dokument da),
    Benutzermenü und Änderungs-Modal (Change Password)
  - PWA per HTTP: Manifest, Icons (192/512/maskable/180), Meta-Tags,
    Service-Worker-Registrierung, Offline-Banner
  - Service Worker + Offline über LOCAL_BASE (localhost-Tunnel, Secure Context):
    SW aktiv, Cache gefüllt, Offline-Reload + Deep-Link zeigen App-Shell mit
    klarer Offline-Meldung, keine API-/Mediendaten im Cache
  - Optional Vorschaubilder (PREVIEW_DIR + PREVIEW_PATH): 1440×900 + 390×844

Usage:
  BASE_URL=http://10.120.1.150:8793 \
  LOCAL_BASE=http://localhost:18793 \
  SHOTS_DIR=/tmp/transcribee-shots \
  ADMIN_USER=admin ADMIN_PASSWORD=... \
  python3 harness/ui_check.py
"""
from __future__ import annotations

import json
import os
import struct
import sys
import urllib.error
import urllib.request
from pathlib import Path

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8793").rstrip("/")
LOCAL_BASE = os.environ.get("LOCAL_BASE", "").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
PREVIEW_DIR = os.environ.get("PREVIEW_DIR", "")
PREVIEW_PATH = os.environ.get("PREVIEW_PATH", "/")
ADMIN_USER = os.environ.get("ADMIN_USER", "")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")
DOCUMENT_ID = os.environ.get("DOCUMENT_ID", "")

MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
MOBILE_HEIGHT = 844
DESKTOP_HEIGHT = 900

CHECK_JS = r"""
(mobile) => {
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
    smallTargets: [],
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

  if (mobile) {
    const sel = 'button, [role="button"], input:not([type="hidden"]):not([type="file"]), select, textarea';
    for (const el of document.querySelectorAll(sel)) {
      if (!visible(el)) continue;
      const r = el.getBoundingClientRect();
      if (r.width < 39.5 || r.height < 39.5) {
        out.smallTargets.push({
          tag: el.tagName,
          name: (el.getAttribute("aria-label") || el.textContent || el.getAttribute("name") || "").trim().slice(0, 30),
          w: Math.round(r.width),
          h: Math.round(r.height),
        });
      }
    }
  }
  return out;
}
"""

FOCUS_JS = r"""
() => {
  const el = document.activeElement;
  if (!el || el === document.body) return {ok: false, tag: "BODY"};
  const cs = getComputedStyle(el);
  const outline = cs.outlineStyle !== "none" && parseFloat(cs.outlineWidth) > 0;
  const shadow = cs.boxShadow && cs.boxShadow !== "none";
  return {
    ok: outline || shadow,
    tag: el.tagName,
    label: (el.getAttribute("aria-label") || el.textContent || "").trim().slice(0, 30),
    outline: cs.outlineStyle + " " + cs.outlineWidth,
    shadow: (cs.boxShadow || "none").slice(0, 40),
  };
}
"""


def http_get(path_or_url, timeout=20):
    url = path_or_url if path_or_url.startswith("http") else BASE + path_or_url
    req = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "transcribee-ui-check"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, dict(exc.headers), exc.read()
    except Exception as exc:  # noqa: BLE001
        return 0, {}, str(exc).encode()


def api_json(method, path, payload=None, token=None):
    data = None
    headers = {"Accept": "application/json"}
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Token {token}"
    req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)


def get_document_id():
    if DOCUMENT_ID:
        return DOCUMENT_ID
    if not (ADMIN_USER and ADMIN_PASSWORD):
        return ""
    try:
        token = api_json("POST", "/api/v1/users/login/", {"username": ADMIN_USER, "password": ADMIN_PASSWORD})["token"]
        docs = api_json("GET", "/api/v1/documents/", token=token)
        for doc in docs:
            if doc.get("name"):
                return doc["id"]
    except Exception:  # noqa: BLE001
        return ""
    return ""


def check_layout(page, name, widths, height, errors, report, mobile):
    for width in widths:
        page.set_viewport_size({"width": width, "height": height})
        page.wait_for_timeout(250)
        res = page.evaluate(CHECK_JS, mobile)
        problems = []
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
        if mobile and res["smallTargets"]:
            problems.append(f"touch targets <40px: {res['smallTargets'][:6]}")
        if res["htmlOverflowX"] != "clip":
            problems.append(f"html overflow-x={res['htmlOverflowX']}")
        if res["htmlOverscrollX"] != "none":
            problems.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
        line = f"[{'OK  ' if not problems else 'FAIL'}] {name} @ {width}px"
        if problems:
            line += " :: " + " | ".join(problems)
            errors.append(f"{name}@{width}: " + " | ".join(problems))
        report.append(line)


def check_focus(page, name, errors, report):
    page.set_viewport_size({"width": 1440, "height": DESKTOP_HEIGHT})
    page.evaluate("() => document.body.focus()")
    page.keyboard.press("Tab")
    page.wait_for_timeout(100)
    res = page.evaluate(FOCUS_JS)
    if res.get("ok"):
        report.append(f"[OK  ] {name}: focus-visible sichtbar ({res.get('tag')} {res.get('outline')})")
    else:
        errors.append(f"{name}: focus-visible nicht sichtbar ({res})")
        report.append(f"[FAIL] {name}: focus-visible fehlt ({res})")


def take_shot(page, name, width, height, full_page=False):
    if not SHOTS:
        return
    Path(SHOTS).mkdir(parents=True, exist_ok=True)
    page.set_viewport_size({"width": width, "height": height})
    page.wait_for_timeout(300)
    page.screenshot(path=str(Path(SHOTS) / f"{name}-{width}.png"), full_page=full_page)


def ui_login(page, errors):
    page.goto(BASE + "/login", wait_until="networkidle", timeout=60000)
    inputs = page.locator("input")
    if inputs.count() < 2:
        errors.append("Login-Formular nicht gefunden")
        return False
    inputs.nth(0).fill(ADMIN_USER)
    inputs.nth(1).fill(ADMIN_PASSWORD)
    page.get_by_role("button", name="Login").click()
    try:
        page.wait_for_url(lambda u: "/login" not in u, timeout=30000)
    except Exception:  # noqa: BLE001
        page.wait_for_timeout(1500)
    if "/login" in page.url:
        errors.append("Login mit ADMIN_USER/ADMIN_PASSWORD fehlgeschlagen")
        return False
    page.wait_for_load_state("networkidle")
    return True


def check_modal(page, kind, errors, report):
    widths = [320, 390, 430] if kind == "mobile" else [320, 390, 768, 1440]
    height = MOBILE_HEIGHT if kind == "mobile" else DESKTOP_HEIGHT
    page.set_viewport_size({"width": widths[0], "height": height})
    page.goto(BASE + "/", wait_until="networkidle", timeout=60000)
    for width in widths:
        page.set_viewport_size({"width": width, "height": height})
        page.wait_for_timeout(200)
        page.locator('[aria-label="user-menu"]').click()
        page.wait_for_timeout(150)
        page.get_by_role("button", name="Change Password").click()
        dialog = page.locator('[role="dialog"] .w-96').first
        try:
            dialog.wait_for(state="visible", timeout=10000)
        except Exception:  # noqa: BLE001
            errors.append(f"Change-Password-Modal@{width}: nicht sichtbar")
            page.keyboard.press("Escape")
            page.wait_for_timeout(300)
            continue
        page.wait_for_timeout(200)
        res = page.evaluate(CHECK_JS, kind == "mobile")
        # Fokus liegt im ersten Modal-Input; horizontales Überlaufen + Fit prüfen
        rect = dialog.evaluate(
            """el => {
              const r = el.getBoundingClientRect();
              const vh = window.innerHeight;
              const top = Math.max(0, Math.round(r.top));
              const bottom = Math.round(r.bottom);
              return {left: Math.round(r.left), right: Math.round(r.right), top: Math.round(r.top),
                      bottom, vw: window.innerWidth, vh, scrollH: document.documentElement.scrollHeight};
            }"""
        )
        problems = []
        if rect["left"] < -0.5 or rect["right"] > rect["vw"] + 0.5:
            problems.append(f"Modal horiz. außerhalb: {rect}")
        if rect["top"] < -0.5:
            problems.append(f"Modal oben abgeschnitten: top={rect['top']}")
        if res["smallInputs"]:
            problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
        if kind == "mobile" and res["smallTargets"]:
            problems.append(f"touch targets <40px: {res['smallTargets'][:6]}")
        if res["scrollWidth"] > width + 1:
            problems.append(f"overflow: doc={res['scrollWidth']}")
        line = f"[{'OK  ' if not problems else 'FAIL'}] change-password-modal @ {width}px"
        if problems:
            line += " :: " + " | ".join(problems)
            errors.append(f"modal@{width}: " + " | ".join(problems))
        report.append(line)
        take_shot(page, f"modal-{kind}", width, height)
        page.keyboard.press("Escape")
        page.wait_for_timeout(350)
        if dialog.count() > 0 and dialog.is_visible():
            page.mouse.click(5, 5)
            page.wait_for_timeout(350)
        # Popup-Menü hinter dem Modal schließen, damit der nächste Durchgang
        # das Menü nicht versehentlich zuklappt.
        page.mouse.click(10, height - 20)
        page.wait_for_timeout(200)


def check_pwa_http(errors, report):
    status, headers, body = http_get("/")
    html = body.decode("utf-8", "replace")
    if status != 200:
        errors.append(f"GET / -> {status}")
    required_html = {
        'viewport-fit=cover': 'meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"',
        'manifest link': 'rel="manifest" href="/manifest.webmanifest"',
        'theme-color': 'name="theme-color"',
        'description': 'name="description"',
        'apple-touch-icon': 'rel="apple-touch-icon" href="/icons/apple-touch-icon-180.png"',
        'apple-mobile-web-app-capable': 'name="apple-mobile-web-app-capable"',
        'apple-mobile-web-app-title': 'name="apple-mobile-web-app-title"',
        'mobile-web-app-capable': 'name="mobile-web-app-capable"',
        'serviceWorker register': 'serviceWorker.register("/sw.js")',
        'offline banner': 'id="lv-offline"',
        'mobile CSS fix': 'id="lv-mobile-fix"',
    }
    for label, needle in required_html.items():
        if needle in html:
            report.append(f"[OK  ] PWA-HTML: {label}")
        else:
            errors.append(f"PWA-HTML fehlt: {label}")
            report.append(f"[FAIL] PWA-HTML fehlt: {label}")

    status, headers, body = http_get("/manifest.webmanifest")
    ctype = headers.get("Content-Type", headers.get("content-type", ""))
    if status == 200 and "manifest" in ctype.lower():
        report.append(f"[OK  ] Manifest: 200, Content-Type {ctype}")
    else:
        errors.append(f"Manifest: status={status} content-type={ctype}")
    manifest = {}
    try:
        manifest = json.loads(body.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"Manifest kein gültiges JSON: {exc}")
    expected = {
        "name": None, "short_name": None, "description": None, "lang": "de",
        "start_url": "/", "scope": "/", "display": "standalone",
        "background_color": None, "theme_color": None,
    }
    for key, want in expected.items():
        val = manifest.get(key)
        if val is None or (want is not None and val != want):
            errors.append(f"Manifest-Feld {key}: {val!r} (erwartet {want!r})")
        else:
            report.append(f"[OK  ] Manifest.{key} = {val!r}")

    icons = {icon.get("src"): icon for icon in manifest.get("icons", []) if isinstance(icon, dict)}
    needed = [
        ("/icons/icon-192.png", (192, 192), "any"),
        ("/icons/icon-512.png", (512, 512), "any"),
        ("/icons/icon-maskable-512.png", (512, 512), "maskable"),
    ]
    for src, size, purpose in needed:
        icon = icons.get(src)
        if not icon:
            errors.append(f"Manifest-Icon fehlt: {src}")
            continue
        if icon.get("sizes") != f"{size[0]}x{size[1]}" or purpose not in str(icon.get("purpose", "")):
            errors.append(f"Manifest-Icon {src}: sizes/purpose falsch: {icon}")
        st, hd, raw = http_get(src)
        ok = st == 200 and raw[:8] == b"\x89PNG\r\n\x1a\n"
        dims = None
        if ok and len(raw) >= 24:
            dims = struct.unpack(">II", raw[16:24])
        if ok and dims == size and "image/png" in hd.get("Content-Type", hd.get("content-type", "")):
            report.append(f"[OK  ] PWA-Icon {src}: {dims[0]}x{dims[1]} ({len(raw)} B)")
        else:
            errors.append(f"PWA-Icon {src}: status={st} dims={dims} ctype={hd.get('Content-Type')}")

    st, hd, raw = http_get("/icons/apple-touch-icon-180.png")
    dims = struct.unpack(">II", raw[16:24]) if st == 200 and len(raw) >= 24 else None
    if st == 200 and dims == (180, 180):
        report.append("[OK  ] apple-touch-icon 180x180")
    else:
        errors.append(f"apple-touch-icon: status={st} dims={dims}")

    st, hd, raw = http_get("/sw.js")
    ctype = hd.get("Content-Type", hd.get("content-type", ""))
    sw = raw.decode("utf-8", "replace")
    if st == 200 and "javascript" in ctype.lower() and "transcribee-shell-" in sw and "__CACHE_VERSION__" not in sw:
        report.append(f"[OK  ] sw.js: 200 ({ctype}), Cache-Name gesetzt")
    else:
        errors.append(f"sw.js: status={st} ctype={ctype} cache-name/placeholder?")
    st, hd, raw = http_get("/favicon.svg")
    if st == 200:
        report.append("[OK  ] favicon.svg: 200")
    else:
        report.append(f"[INFO] favicon.svg: {st}")


def check_offline(browser, document_id, errors, report):
    if not LOCAL_BASE:
        report.append("[SKIP] Service Worker/Offline: LOCAL_BASE nicht gesetzt")
        return
    ctx = browser.new_context(
        viewport={"width": 390, "height": MOBILE_HEIGHT},
        is_mobile=True,
        has_touch=True,
        device_scale_factor=2,
    )
    page = ctx.new_page()
    sw_errors = []
    page.on("pageerror", lambda exc: sw_errors.append(f"pageerror: {exc}"))
    try:
        resp = page.goto(LOCAL_BASE + "/login", wait_until="networkidle", timeout=60000)
        if resp is None or resp.status >= 400:
            errors.append(f"Offline-Check: Login-Seite über LOCAL_BASE nicht erreichbar ({(resp.status if resp else '?')})")
            return
        ready = page.evaluate(
            "() => Promise.race([navigator.serviceWorker.ready.then(r => !!r.active), new Promise(r => setTimeout(() => r(false), 15000))])"
        )
        if not ready:
            errors.append("Service Worker nicht aktiv (navigator.serviceWorker.ready Timeout)")
            return
        page.wait_for_function(
            "async () => { const keys = await caches.keys(); return keys.some(k => k.startsWith('transcribee-shell-')); }",
            timeout=15000,
        )
        cache_info = page.evaluate(
            """async () => {
              const keys = await caches.keys();
              const out = {keys, entries: []};
              for (const key of keys) {
                const cache = await caches.open(key);
                const reqs = await cache.keys();
                for (const req of reqs) out.entries.push(new URL(req.url).pathname);
              }
              return out;
            }"""
        )
        entries = set(cache_info["entries"])
        shell_keys = [k for k in cache_info["keys"] if k.startswith("transcribee-shell-")]
        if shell_keys:
            report.append(f"[OK  ] Service Worker aktiv, Cache {shell_keys[0]} ({len(entries)} Einträge)")
        if "/" in entries and any(e.startswith("/assets/") for e in entries):
            report.append("[OK  ] Shell + JS/CSS-Assets im Cache")
        else:
            errors.append(f"Offline-Cache unvollständig: {sorted(entries)[:10]}")
        if any(e.startswith("/api/") or e.startswith("/media/") for e in entries):
            errors.append("Offline-Cache enthält API-/Medienpfade (nicht erlaubt)")
        else:
            report.append("[OK  ] Keine API-/Mediendaten im Cache")

        ctx.set_offline(True)
        page.reload(wait_until="domcontentloaded", timeout=20000)
        page.wait_for_timeout(1000)
        banner_visible = page.locator("#lv-offline").is_visible()
        body_text = page.locator("body").inner_text(timeout=10000)
        root_html = page.evaluate("() => document.getElementById('root')?.innerHTML.length || 0")
        if banner_visible and "Offline: Keine Verbindung" in body_text:
            report.append("[OK  ] Offline-Reload: App-Shell + deutliches Offline-Banner")
        else:
            errors.append(f"Offline-Reload: Banner sichtbar={banner_visible}, Text={body_text[:120]!r}")
        if root_html > 50:
            report.append(f"[OK  ] Offline-Shell gerendert ({root_html} Zeichen in #root)")
        else:
            errors.append(f"Offline-Shell leer (#root={root_html} Zeichen)")

        page.goto(LOCAL_BASE + "/about", wait_until="domcontentloaded", timeout=20000)
        page.wait_for_timeout(700)
        deep_banner = page.locator("#lv-offline").is_visible()
        deep_root = page.evaluate("() => document.getElementById('root')?.innerHTML.length || 0")
        if deep_banner and deep_root > 50:
            report.append("[OK  ] Offline-Deep-Link /about: App-Shell + Offline-Banner")
        else:
            errors.append(f"Offline-Deep-Link: Banner={deep_banner}, #root={deep_root}")

        ctx.set_offline(False)
        page.reload(wait_until="domcontentloaded", timeout=20000)
        page.wait_for_timeout(700)
        if page.locator("#lv-offline").is_visible():
            errors.append("Offline-Banner nach set_offline(False) weiter sichtbar")
        else:
            report.append("[OK  ] Banner nach Online-Verbindung wieder ausgeblendet")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"Offline-Check abgebrochen: {exc}")
    finally:
        if sw_errors:
            errors.append(f"Offline-Check Page-Errors: {sw_errors[:3]}")
        ctx.close()


def run_context(browser_context, kind, document_id, errors, report, preview=False):
    page = browser_context.new_page()
    page_errors = []
    page.on("pageerror", lambda exc: page_errors.append(str(exc)))

    resp = page.goto(BASE + "/login", wait_until="networkidle", timeout=60000)
    if resp is None or resp.status >= 400:
        errors.append(f"/login HTTP {resp.status if resp else '?'}")
    body_text = page.locator("body").inner_text(timeout=10000)
    if "transcribee login" not in body_text.lower():
        errors.append("/login rendert nicht den erwarteten Inhalt")
    take_shot(page, "login", 390 if kind == "mobile" else 1440, MOBILE_HEIGHT if kind == "mobile" else DESKTOP_HEIGHT)
    if kind == "mobile":
        check_layout(page, "login", MOBILE_WIDTHS, MOBILE_HEIGHT, errors, report, True)
    else:
        check_layout(page, "login", DESKTOP_WIDTHS, DESKTOP_HEIGHT, errors, report, False)

    if not (ADMIN_USER and ADMIN_PASSWORD):
        report.append("[SKIP] eingeloggte Seiten: ADMIN_USER/ADMIN_PASSWORD nicht gesetzt")
        if page_errors:
            errors.append(f"JS-Fehler ({kind}/login): {page_errors[:3]}")
        page.close()
        return
    if not ui_login(page, errors):
        if page_errors:
            errors.append(f"JS-Fehler ({kind}/login): {page_errors[:3]}")
        page.close()
        return

    pages = [("home", "/"), ("new", "/new"), ("about", "/about")]
    if document_id:
        pages.append(("document", f"/document/{document_id}"))
    for name, path in pages:
        try:
            resp = page.goto(BASE + path, wait_until="networkidle", timeout=60000)
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{name} ({path}) nicht erreichbar: {exc}")
            continue
        page.wait_for_timeout(700 if name == "document" else 300)
        if resp is not None and resp.status >= 400:
            errors.append(f"{name} HTTP {resp.status}")
        take_shot(page, name, 390 if kind == "mobile" else 1440,
                  MOBILE_HEIGHT if kind == "mobile" else DESKTOP_HEIGHT)
        if kind == "mobile":
            check_layout(page, name, MOBILE_WIDTHS, MOBILE_HEIGHT, errors, report, True)
        else:
            check_layout(page, name, DESKTOP_WIDTHS, DESKTOP_HEIGHT, errors, report, False)
            check_focus(page, name, errors, report)
        if name == "home":
            for w in ([320, 390, 430] if kind == "mobile" else [768, 1440, 1920]):
                take_shot(page, name, w, MOBILE_HEIGHT if kind == "mobile" else DESKTOP_HEIGHT)

    check_modal(page, kind, errors, report)

    if preview and PREVIEW_DIR:
        out = Path(PREVIEW_DIR)
        out.mkdir(parents=True, exist_ok=True)
        path = PREVIEW_PATH
        if "{document_id}" in path and document_id:
            path = path.replace("{document_id}", document_id)
        if "{document_id}" in path and not document_id:
            path = "/"
        page.goto(BASE + path, wait_until="networkidle", timeout=60000)
        page.wait_for_timeout(1000)
        if kind == "mobile":
            page.set_viewport_size({"width": 390, "height": MOBILE_HEIGHT})
            page.wait_for_timeout(400)
            page.screenshot(path=str(out / "preview-mobile.png"), full_page=False, scale="css")
            report.append(f"[OK  ] Vorschaubild mobil: {out / 'preview-mobile.png'} (390x844)")
        else:
            page.set_viewport_size({"width": 1440, "height": 900})
            page.wait_for_timeout(400)
            page.screenshot(path=str(out / "preview.png"), full_page=False)
            report.append(f"[OK  ] Vorschaubild Desktop: {out / 'preview.png'} (1440x900)")

    if page_errors:
        errors.append(f"JS-Fehler ({kind}): {page_errors[:5]}")
    page.close()


def main() -> int:
    errors: list[str] = []
    report: list[str] = []
    document_id = get_document_id()
    print(f"Ziel: BASE={BASE} LOCAL={LOCAL_BASE or '-'} Dokument={document_id or '-'}")
    check_pwa_http(errors, report)

    with sync_playwright() as p:
        browser = p.chromium.launch()
        check_offline(browser, document_id, errors, report)

        desktop_ctx = browser.new_context(
            viewport={"width": 1440, "height": DESKTOP_HEIGHT},
            device_scale_factor=1,
        )
        run_context(desktop_ctx, "desktop", document_id, errors, report, preview=bool(PREVIEW_DIR))
        desktop_ctx.close()

        mobile_ctx = browser.new_context(
            viewport={"width": 390, "height": MOBILE_HEIGHT},
            is_mobile=True,
            has_touch=True,
            device_scale_factor=2,
        )
        run_context(mobile_ctx, "mobile", document_id, errors, report, preview=bool(PREVIEW_DIR))
        mobile_ctx.close()
        browser.close()

    for line in report:
        print(line)
    print("─" * 68)
    if errors:
        print(f"❌ UI-Check: {len(errors)} Problem(e)")
        for err in errors:
            print("  -", err)
        return 1
    print(f"✅ UI-Check: 0 Probleme (Mobile {', '.join(map(str, MOBILE_WIDTHS))} px; "
          f"Desktop {', '.join(map(str, DESKTOP_WIDTHS))} px; PWA{', Offline' if LOCAL_BASE else ''})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
