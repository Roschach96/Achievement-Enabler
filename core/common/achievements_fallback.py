"""
achievements_fallback.py - build steam_settings\\achievements.json (+ img\\)
when generate_emu_config produced no usable achievement schema.

Keyless fallback order (first source with usable data wins):
  1. Steam IPlayerService/GetGameAchievements (no API key; language= then l=)
  2. Steam Community embedded JSON (valve-ssr-data -> renderContext.queryData
     -> queries -> ["achievements", <appid>, "schema_v2" | "schema"])
  3. SteamDB /app/<appid>/stats/ via Playwright (HTML first, DOM second)

Output matches generate_emu_config's format (displayName/description are
{"english": ...} dicts), so every adapter reads it unchanged.

Usage: achievements_fallback.py <appid> <steam_settings_dir> [--languages all|english,german,...]
Translations: every Steam language is requested; languages the game doesn't
have (Steam answers in English) are left out.
Exit code: 0 = achievements.json written, 1 = no source returned usable data,
           2 = Steam confirms the game has no achievements (nothing written).
"""
import argparse
import concurrent.futures
import html as html_lib
import json
import os
import re
import sys
import urllib.parse
import urllib.request

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36")
ICON_BASE = "https://cdn.fastly.steamstatic.com/steamcommunity/public/images/apps/{appid}/{file}"
ID_RE = re.compile(r"^[A-Za-z0-9_.\-]{1,128}$")


# ── helpers ──────────────────────────────────────────────────────────────────
def http_get(url, timeout=30):
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Language": "en-US,en;q=0.9"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def to_bool(v):
    if isinstance(v, str):
        return v.strip().lower() in ("1", "true", "yes")
    return bool(v)


def to_pct(v):
    try:
        f = float(v)
        return f if 0.0 <= f <= 100.0 else None
    except (TypeError, ValueError):
        return None


def icon_url(appid, ref):
    if not ref:
        return None
    ref = str(ref).strip()
    if ref.startswith("//"):
        return "https:" + ref
    if ref.startswith("http"):
        return ref
    if "." not in ref:
        ref += ".jpg"
    return ICON_BASE.format(appid=appid, file=ref)


def validate(achs):
    """Keep entries with a valid, unique API ID and a non-empty name."""
    out, seen = [], set()
    for a in achs:
        aid = str(a.get("id") or "").strip()
        name = (a.get("name") or "").strip()
        if not ID_RE.match(aid) or aid in seen or not name:
            continue
        seen.add(aid)
        out.append(a)
    return out


# Steam's API language codes (english first). Unsupported languages come back
# as the English text, so a language is kept only if at least one entry differs.
STEAM_LANGUAGES = [
    "english", "german", "french", "italian", "spanish", "latam", "brazilian",
    "portuguese", "russian", "polish", "czech", "hungarian", "romanian",
    "bulgarian", "greek", "ukrainian", "turkish", "dutch", "danish", "finnish",
    "norwegian", "swedish", "japanese", "koreana", "schinese", "tchinese",
    "thai", "vietnamese", "indonesian", "arabic",
]
# Key names as generate_emu_config writes them.
LANG_KEY = {"latam": "LATAM"}


def merge_languages(achs, fetch_one, languages):
    """fetch_one(lang) -> {api_id: (name, desc)}; runs in parallel, merges into
    achs[i]["loc"][lang] only for languages that are really translated."""
    others = [l for l in languages if l != "english"]
    if not achs or not others:
        return
    eng = {a["id"]: (a["name"], a["desc"]) for a in achs}

    def job(lang):
        try:
            return lang, fetch_one(lang)
        except Exception:
            return lang, {}

    kept = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        for lang, loc in ex.map(job, others):
            if not loc or all(loc.get(i) == eng[i] for i in eng if i in loc):
                continue  # not available / English fallback only
            kept.append(lang)
            for a in achs:
                if a["id"] in loc:
                    a.setdefault("loc", {})[LANG_KEY.get(lang, lang)] = loc[a["id"]]
    print(f"[INFO]   Translations found: {', '.join(['english'] + kept)}")


# ── 1. Steam GetGameAchievements (keyless) ──────────────────────────────────
def from_steam_api(appid, languages=("english",)):
    achs, param = _steam_api_lang(appid, "english")
    if achs:
        def fetch(lang):
            got, _ = _steam_api_lang(appid, lang, (param,))
            return {a["id"]: (a["name"], a["desc"]) for a in got}
        merge_languages(achs, fetch, languages)
    return achs


def _steam_api_lang(appid, lang, params=("language", "l")):
    base = "https://api.steampowered.com/IPlayerService/GetGameAchievements/v1/"
    for param in params:
        url = f"{base}?appid={appid}&{param}={lang}"
        try:
            data = json.loads(http_get(url))
        except Exception as e:
            if lang == "english":
                print(f"[INFO]   GetGameAchievements ({param}=) failed: {e}")
            continue
        raw = (data.get("response") or {}).get("achievements") or []
        achs = validate([{
            "id": a.get("internal_name"),
            "name": a.get("localized_name"),
            "desc": a.get("localized_desc") or "",
            "hidden": to_bool(a.get("hidden")),
            "icon": icon_url(appid, a.get("icon")),
            "icon_gray": icon_url(appid, a.get("icon_gray")),
            "percent": to_pct(a.get("player_percent_unlocked")),
        } for a in raw if isinstance(a, dict)])
        if achs:
            return achs, param
    return [], None


def steam_confirms_no_achievements(appid):
    """True only when Steam answers both lookups successfully and both say
    the game has none: the Store lists no achievements AND the keyless
    GetGameAchievements returns an empty list. A failed request is never
    taken as "none" - that stays "unknown" and the other sources still run."""
    try:
        store = json.loads(http_get(
            f"https://store.steampowered.com/api/appdetails?appids={appid}&cc=us&l=english"))
        entry = store.get(str(appid)) or {}
        if not entry.get("success"):
            return False
        total = ((entry.get("data") or {}).get("achievements") or {}).get("total") or 0
        if int(total) > 0:
            return False
    except Exception:
        return False
    try:
        data = json.loads(http_get(
            f"https://api.steampowered.com/IPlayerService/GetGameAchievements/v1/?appid={appid}&language=english"))
    except Exception:
        return False
    resp = data.get("response") if isinstance(data, dict) else None
    return isinstance(resp, dict) and not (resp.get("achievements") or [])


# ── 2. Steam Community embedded JSON ────────────────────────────────────────
def _maybe_json(v):
    if isinstance(v, str):
        s = v.strip()
        if s[:1] in ("{", "["):
            try:
                return json.loads(s)
            except ValueError:
                pass
    return v


def _extract_ssr(page):
    pats = [
        r'<script[^>]*id=["\']valve-ssr-data["\'][^>]*>(.*?)</script>',
        r'data-valve-ssr-data=["\'](.*?)["\']',
        r'window\.SSR\.renderContext\s*=\s*JSON\.parse\(\s*("(?:[^"\\]|\\.)*")\s*\)',
    ]
    for p in pats:
        m = re.search(p, page, re.S)
        if not m:
            continue
        txt = html_lib.unescape(m.group(1).strip())
        try:
            obj = json.loads(txt)
            obj = _maybe_json(obj)  # JSON.parse("...") yields a string first
            if isinstance(obj, (dict, list)):
                return obj
        except ValueError:
            continue
    return None


def _find_queries(node):
    """Walk to renderContext.queryData.queries, tolerating string-encoded levels."""
    node = _maybe_json(node)
    if isinstance(node, dict):
        if "queries" in node and isinstance(_maybe_json(node["queries"]), list):
            return _maybe_json(node["queries"])
        for k in ("renderContext", "queryData"):
            if k in node:
                r = _find_queries(node[k])
                if r:
                    return r
        for v in node.values():
            r = _find_queries(v)
            if r:
                return r
    elif isinstance(node, list):
        for v in node:
            r = _find_queries(v)
            if r:
                return r
    return None


ID_KEYS = ("api_name", "strApiName", "internal_name", "apiname", "strID", "name")
NAME_KEYS = ("display_name", "displayName", "localized_name", "strName", "title", "name")
DESC_KEYS = ("description", "localized_desc", "strDescription", "desc")
HIDDEN_KEYS = ("hidden", "bHidden", "is_hidden")
ICON_KEYS = ("icon", "icon_url", "strImage", "image", "icon_open")
GRAY_KEYS = ("icon_gray", "icongray", "icon_gray_url", "strImageUnachieved", "icon_closed")
PCT_KEYS = ("percent", "global_percent", "flAchieved", "player_percent_unlocked")


def _first(d, keys, skip=None):
    for k in keys:
        if k != skip and d.get(k) not in (None, ""):
            return d[k], k
    return None, None


def _achievement_list(node):
    """Find the first list of dicts that looks like an achievement schema."""
    node = _maybe_json(node)
    if isinstance(node, list) and node and all(isinstance(x, dict) for x in node):
        sample = node[0]
        aid, k = _first(sample, ID_KEYS)
        nm, _ = _first(sample, NAME_KEYS, skip=k)
        if aid and nm:
            return node
    if isinstance(node, dict):
        for v in node.values():
            r = _achievement_list(v)
            if r:
                return r
    elif isinstance(node, list):
        for v in node:
            r = _achievement_list(v)
            if r:
                return r
    return None


def _community_page(appid, lang):
    url = f"https://steamcommunity.com/achievements/{appid}?l={urllib.parse.quote(lang)}"
    page = http_get(url).decode("utf-8", "replace")
    ssr = _extract_ssr(page)
    queries = _find_queries(ssr) if ssr else None
    if not queries:
        return []
    by_kind = {}
    for q in queries:
        q = _maybe_json(q)
        if not isinstance(q, dict):
            continue
        key = q.get("queryKey") or q.get("key") or []
        if (isinstance(key, list) and len(key) >= 3 and key[0] == "achievements"
                and str(key[1]) == str(appid) and key[2] in ("schema_v2", "schema")):
            data = (q.get("state") or {}).get("data", q.get("data"))
            by_kind[key[2]] = data
    for kind in ("schema_v2", "schema"):
        lst = _achievement_list(by_kind.get(kind))
        if not lst:
            continue
        out = []
        for a in lst:
            aid, k = _first(a, ID_KEYS)
            nm, _ = _first(a, NAME_KEYS, skip=k)
            ds, _ = _first(a, DESC_KEYS)
            hd, _ = _first(a, HIDDEN_KEYS)
            ic, _ = _first(a, ICON_KEYS)
            ig, _ = _first(a, GRAY_KEYS)
            pc, _ = _first(a, PCT_KEYS)
            out.append({"id": aid, "name": nm, "desc": ds or "", "hidden": to_bool(hd),
                        "icon": icon_url(appid, ic), "icon_gray": icon_url(appid, ig),
                        "percent": to_pct(pc)})
        out = validate(out)
        if out:
            return out
    return []


def from_community(appid, languages):
    try:
        achs = _community_page(appid, "english")
    except Exception as e:
        print(f"[INFO]   Steam Community page failed: {e}")
        return []
    def fetch(lang):  # matched by achievement API ID
        return {a["id"]: (a["name"], a["desc"]) for a in _community_page(appid, lang)}
    merge_languages(achs, fetch, languages)
    return achs


# ── 3. SteamDB (Playwright) ─────────────────────────────────────────────────
def _ensure_playwright():
    import importlib.util
    import subprocess
    for mod, pkg in (("bs4", "beautifulsoup4"), ("playwright", "playwright")):
        if importlib.util.find_spec(mod) is None:
            print(f"[SETUP] Installing missing package: {pkg}")
            subprocess.check_call([sys.executable, "-m", "pip", "install", pkg])
    subprocess.check_call([sys.executable, "-m", "playwright", "install", "chromium"],
                          stdout=subprocess.DEVNULL)


def _steamdb_from_html(appid, page):
    from bs4 import BeautifulSoup
    soup = BeautifulSoup(page, "html.parser")
    out = []
    for el in soup.select('[id^="achievement-"], .achievement'):
        api = el.select_one(".achievement_api")
        aid = api.get_text(strip=True) if api else el.get("id", "").replace("achievement-", "", 1)
        nm = el.select_one(".achievement_name")
        ds = el.select_one(".achievement_desc")
        spoiler = ds.select_one(".achievement_spoiler") if ds else None
        imgs = el.select("img")
        icon = imgs[0].get("src") or imgs[0].get("data-src") if imgs else None
        gray = None
        for i in imgs:
            g = i.get("data-name") or ""
            if g and g not in (icon or ""):
                gray = g
        out.append({
            "id": aid, "name": nm.get_text(strip=True) if nm else "",
            "desc": (spoiler or ds).get_text(" ", strip=True) if ds else "",
            "hidden": spoiler is not None or "hidden" in " ".join(el.get("class", [])),
            "icon": icon_url(appid, icon), "icon_gray": icon_url(appid, gray) or icon_url(appid, icon),
            "percent": None,
        })
    return validate(out)


DOM_JS = """() => Array.from(document.querySelectorAll('[id^="achievement-"], .achievement')).map(el => {
  const q = s => el.querySelector(s);
  const imgs = Array.from(el.querySelectorAll('img'));
  const sp = q('.achievement_desc .achievement_spoiler');
  return {
    id: (q('.achievement_api') || {}).textContent || (el.id || '').replace(/^achievement-/, ''),
    name: ((q('.achievement_name') || {}).textContent || '').trim(),
    desc: ((sp || q('.achievement_desc') || {}).textContent || '').trim(),
    hidden: !!sp,
    icon: imgs.length ? (imgs[0].currentSrc || imgs[0].src) : null,
    gray: imgs.map(i => i.dataset.name).filter(Boolean).pop() || null
  };
})"""


def from_steamdb(appid):
    try:
        _ensure_playwright()
        from playwright.sync_api import sync_playwright
    except Exception as e:
        print(f"[INFO]   Playwright setup failed: {e}")
        return []
    url = f"https://steamdb.info/app/{appid}/stats/"
    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True, args=[
                "--disable-blink-features=AutomationControlled", "--no-sandbox"])
            try:
                page = browser.new_context(user_agent=UA, viewport={"width": 1280, "height": 900}).new_page()
                resp = page.goto(url, wait_until="domcontentloaded", timeout=45000)
                if resp is None or resp.status >= 400:
                    # Cloudflare challenge pages often return 403 then reload
                    page.wait_for_timeout(8000)
                try:
                    page.wait_for_selector('[id^="achievement-"], .achievement', timeout=20000)
                except Exception:
                    pass
                achs = _steamdb_from_html(appid, page.content())
                if achs:
                    return achs
                raw = page.evaluate(DOM_JS)
                return validate([{
                    "id": (r.get("id") or "").strip(), "name": r.get("name"), "desc": r.get("desc") or "",
                    "hidden": bool(r.get("hidden")), "icon": icon_url(appid, r.get("icon")),
                    "icon_gray": icon_url(appid, r.get("gray")) or icon_url(appid, r.get("icon")),
                    "percent": None,
                } for r in raw])
            finally:
                browser.close()
    except Exception as e:
        print(f"[INFO]   SteamDB failed: {e}")
        return []


# ── configs.app.ini (DLC list + cloud-save folders) ─────────────────────────
def fetch_dlcs(appid):
    """[(dlc_id, name)] from the public Store API, or None if the lookup failed."""
    try:
        data = json.loads(http_get(
            f"https://store.steampowered.com/api/appdetails?appids={appid}&cc=us&l=english"))
        entry = data.get(str(appid)) or {}
        if not entry.get("success"):
            return None
        ids = [int(x) for x in (entry.get("data") or {}).get("dlc") or []]
    except Exception as e:
        print(f"[INFO]   DLC lookup failed: {e}")
        return None
    names = {}
    if ids:  # names for all DLCs in one call
        try:
            req = {"ids": [{"appid": i} for i in ids],
                   "context": {"language": "english", "country_code": "US"},
                   "data_request": {}}
            url = ("https://api.steampowered.com/IStoreBrowseService/GetItems/v1/?input_json="
                   + urllib.parse.quote(json.dumps(req)))
            for it in (json.loads(http_get(url)).get("response") or {}).get("store_items") or []:
                if it.get("appid") and it.get("name"):
                    names[int(it["appid"])] = it["name"]
        except Exception:
            pass

        def one(i):  # fallback per DLC
            try:
                d = json.loads(http_get(
                    f"https://store.steampowered.com/api/appdetails?appids={i}&cc=us&l=english"))
                return i, ((d.get(str(i)) or {}).get("data") or {}).get("name")
            except Exception:
                return i, None
        missing = [i for i in ids if i not in names]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            for i, n in ex.map(one, missing):
                if n:
                    names[i] = n
    return [(i, names.get(i) or f"DLC {i}") for i in ids]


def _vdf_parse(text):
    """Minimal KeyValues parser for SteamCMD's app_info_print output."""
    toks = [(re.sub(r'\\(.)', r'\1', q), b)  # unescape \\ and \"
            for q, b in re.findall(r'"((?:[^"\\]|\\.)*)"|([{}])', text)]
    pos = 0

    def block():
        nonlocal pos
        d = {}
        while pos < len(toks):
            key, brace = toks[pos]
            pos += 1
            if brace == "}":
                return d
            if brace == "{":
                continue
            if pos < len(toks) and toks[pos][1] == "{":
                pos += 1
                d[key] = block()
            elif pos < len(toks):
                d[key] = toks[pos][0]
                pos += 1
        return d
    return block()


def _find_key(node, key):
    if isinstance(node, dict):
        if key in node:
            return node[key]
        for v in node.values():
            r = _find_key(v, key)
            if r is not None:
                return r
    return None


def cloud_dirs(manifest_path):
    """{"win": [...], "linux": [...]} from the manifest's ufs/savefiles, as
    generate_emu_config writes them ({::root::}/path)."""
    try:
        with open(manifest_path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return {}
    i = text.find("{")
    ufs = _find_key(_vdf_parse(text[i:] if i >= 0 else text), "ufs")
    saves = (ufs or {}).get("savefiles") if isinstance(ufs, dict) else None
    if not isinstance(saves, dict):
        return {}

    def fmt(root, path):
        path = re.sub(r"[\\/]+", "/", path).strip("/")
        path = re.sub(r"\{(\w+)\}", r"{::\1::}", path)  # {64BitSteamID} -> {::64BitSteamID::}
        return "{::" + root + "::}" + ("/" + path if path else "")

    win, linux = [], []
    for e in saves.values():
        if not isinstance(e, dict) or not e.get("root"):
            continue
        d = fmt(e["root"], e.get("path", ""))
        plats = (e.get("platforms") or {}).values() if isinstance(e.get("platforms"), dict) else []
        plats = {p.lower() for p in plats}
        if not plats or "windows" in plats or "all" in plats:
            if d not in win:
                win.append(d)
        if not plats or "linux" in plats or "all" in plats or "windows" in plats:
            if d not in linux:
                linux.append(d)
    return {k: v for k, v in (("win", win), ("linux", linux)) if v}


def write_app_ini(appid, steam_settings, manifest):
    path = os.path.join(steam_settings, "configs.app.ini")
    if os.path.isfile(path):
        return  # generate_emu_config's own file wins
    dlcs = fetch_dlcs(appid)
    dirs = cloud_dirs(manifest) if manifest else {}
    if not dlcs and not dirs:
        return
    out = []
    if dlcs:
        out += ["[app::dlcs]", "# should the emu report all DLCs as unlocked, default=1",
                "unlock_all=0"] + [f"{i}={n}" for i, n in dlcs] + [""]
    for plat in ("win", "linux"):
        if plat in dirs:
            out += [f"[app::cloud_save::{plat}]"] + [
                f"dir{n}={d}" for n, d in enumerate(dirs[plat], 1)] + [""]
    os.makedirs(steam_settings, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print(f"[INFO] configs.app.ini written: {len(dlcs or [])} DLC(s), "
          f"{len(dirs.get('win', []))} cloud-save folder(s).")


# ── output ──────────────────────────────────────────────────────────────────
def _download(url, dest):
    if os.path.isfile(dest) and os.path.getsize(dest) > 0:
        return True
    try:
        data = http_get(url, timeout=20)
        if data:
            with open(dest, "wb") as f:
                f.write(data)
            return True
    except Exception:
        pass
    return False


def write_output(appid, achs, steam_settings):
    img_dir = os.path.join(steam_settings, "img")
    os.makedirs(img_dir, exist_ok=True)

    jobs = {}
    def local(url):
        if not url:
            return None
        fname = os.path.basename(urllib.parse.urlparse(url).path) or None
        if fname:
            jobs[fname] = url
            return "img/" + fname
        return None

    entries = []
    for a in achs:
        icon = local(a["icon"])
        gray = local(a["icon_gray"]) or icon
        display = {"english": a["name"]}
        desc = {"english": a["desc"]}
        for lang, (n, d) in (a.get("loc") or {}).items():
            display[lang], desc[lang] = n, d
        e = {"description": desc, "displayName": display, "hidden": 1 if a["hidden"] else 0,
             "name": a["id"]}
        if icon:
            e["icon"] = icon
        if gray:
            e["icon_gray"] = gray
            e["icongray"] = gray
        entries.append(e)

    ok = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        for r in ex.map(lambda kv: _download(kv[1], os.path.join(img_dir, kv[0])), jobs.items()):
            ok += bool(r)
    if jobs and ok < len(jobs):
        print(f"[WARN] {len(jobs) - ok} of {len(jobs)} achievement icons could not be downloaded.")

    with open(os.path.join(steam_settings, "achievements.json"), "w", encoding="utf-8") as f:
        json.dump(entries, f, indent=4, ensure_ascii=False)
    appid_txt = os.path.join(steam_settings, "steam_appid.txt")
    if not os.path.isfile(appid_txt):
        with open(appid_txt, "w", encoding="ascii") as f:
            f.write(str(appid))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("appid")
    ap.add_argument("steam_settings")
    ap.add_argument("--manifest", default=os.environ.get("AE_MANIFEST_FILE"),
                    help="SteamCMD app_info_print output (for cloud-save folders)")
    ap.add_argument("--languages", default="all",
                    help="'all' (default) or a comma list of Steam language codes")
    args = ap.parse_args()
    appid = args.appid.strip()
    langs = (STEAM_LANGUAGES if args.languages.strip().lower() == "all"
             else [l.strip().lower() for l in args.languages.split(",") if l.strip()])

    sources = (
        ("Steam GetGameAchievements (keyless)", lambda: from_steam_api(appid, langs)),
        ("Steam Community embedded JSON", lambda: from_community(appid, langs)),
        ("SteamDB", lambda: from_steamdb(appid)),
    )
    try:
        write_app_ini(appid, args.steam_settings, args.manifest)
    except Exception as e:
        print(f"[INFO]   configs.app.ini not written: {e}")

    for label, fn in sources:
        print(f"[INFO] Achievement fallback: trying {label}...")
        achs = fn()
        if achs:
            os.makedirs(args.steam_settings, exist_ok=True)
            write_output(appid, achs, args.steam_settings)
            print(f"[INFO] Achievement fallback: {len(achs)} achievements from {label}.")
            return 0
        print(f"[INFO]   {label}: no usable achievements.")
        if fn is sources[0][1] and steam_confirms_no_achievements(appid):
            # Confirmed "no achievements" is not the same as broken output -
            # no point scraping the Community page or SteamDB for it.
            print("[INFO] Achievement fallback: Steam confirms this game has no achievements.")
            return 2
    print("[WARN] Achievement fallback: no source returned usable achievements.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
