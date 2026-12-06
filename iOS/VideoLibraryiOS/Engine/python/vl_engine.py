"""yt-dlp entry points for the iOS app.

Swift calls these through PythonBridge (`vl_python_call`) as
`function(token, argument_json) -> str`. Progress and log lines go back
through `_vlhost.emit(token, json_line)`; a True return means the user
cancelled.

Python only *extracts* here: it resolves formats, stream URLs, headers,
captions and the info dict. Swift downloads the streams with a background
URLSession and merges them with AVFoundation, so downloads survive app switches.
`download` is the fallback for formats that need yt-dlp's own downloader
(e.g. fragmented DASH from other sites).
"""

import json
import os
import sys

import _vlhost


class Cancelled(Exception):
    pass


def _emit(token, event, **payload):
    payload["event"] = event
    if _vlhost.emit(token, json.dumps(payload, ensure_ascii=False, default=str)):
        raise Cancelled("Cancelled")


class _Logger:
    """Forwards yt-dlp's log lines. `ERROR:` lines keep yt-dlp's prefix so the
    shared DownloadFailure.fromOutput matcher works on them unchanged."""

    def __init__(self, token):
        self.token = token

    def debug(self, message):
        # yt-dlp sends info lines through debug() with a "[debug] " prefix for real debug output.
        if not message.startswith("[debug] "):
            _emit(self.token, "log", level="info", line=message)

    def info(self, message):
        _emit(self.token, "log", level="info", line=message)

    def warning(self, message):
        _emit(self.token, "log", level="warning", line="WARNING: " + message)

    def error(self, message):
        _emit(self.token, "log", level="error", line=message)


def _patch_solver():
    """YouTube's challenge solver sets `globalThis.location` to a youtube.com
    URL (meant for Deno/Node, where it's just a variable). In the WebKit
    plugin's real web view that assignment navigates the page, and iOS hands
    the youtube.com link to the YouTube app. Rename the variable instead."""
    try:
        from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
    except Exception:
        return
    if getattr(EJSBaseJCP, "_vl_no_navigation", False):
        return
    original = EJSBaseJCP._construct_stdin

    def construct(self, *args, **kwargs):
        return original(self, *args, **kwargs).replace("globalThis.location =", "globalThis.__vlLocation =")

    EJSBaseJCP._construct_stdin = construct
    EJSBaseJCP._vl_no_navigation = True


def _params(token, args):
    _patch_solver()
    """Builds YoutubeDL params matching the Mac app's command line (YtDlpService.download)."""
    params = {
        "logger": _Logger(token),
        "noprogress": True,
        "ignoreerrors": False,   # the Mac's --ignore-errors only matters for playlists/subtitles here
        "noplaylist": not args.get("allowPlaylist", False),
        "outtmpl": {"default": "%(uploader)s/%(title)s [%(id)s].%(ext)s"},
        "format": args.get("format") or "bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4][vcodec^=avc1]/best[vcodec^=avc1]",
        "merge_output_format": "mp4",
        "writesubtitles": True,
        "writeautomaticsub": True,
        "subtitleslangs": ["en", "en-orig"],
        "writethumbnail": True,
        "windowsfilenames": False,
        "http_chunk_size": 10 * 1024 * 1024,
        "hls_prefer_native": True,   # no ffmpeg on the phone
    }
    if args.get("formatSort"):
        params["format_sort"] = list(args["formatSort"])
    if args.get("cookieFile"):
        params["cookiefile"] = args["cookieFile"]
    if args.get("extractorArgs"):
        params["extractor_args"] = args["extractorArgs"]
    if args.get("paths"):
        params["paths"] = args["paths"]
    if args.get("outtmpl"):
        params["outtmpl"] = {"default": args["outtmpl"]}
    return params


def _format_summary(f):
    keys = ("format_id", "ext", "url", "protocol", "vcodec", "acodec", "width", "height",
            "fps", "tbr", "filesize", "filesize_approx", "http_headers", "manifest_url",
            # Cookies yt-dlp holds for the stream's own domain (TikTok's file
            # links need the one set while reading the page). Kept in memory
            # by Swift for the request; never logged or written to disk.
            "cookies")
    return {k: f.get(k) for k in keys if f.get(k) is not None}


def _yt_dlp_origin():
    import yt_dlp
    return "updated" if "yt-dlp-update" in (getattr(yt_dlp, "__file__", "") or "") else "bundled"


def prepare(token, argument):
    """Imports yt-dlp once at startup. A copy from "Update yt-dlp" (yt-dlp.zip
    and the yt-dlp-ejs wheel) is tried first; if it doesn't import, it is
    dropped and the bundled copy is used, so a bad update can't break downloads."""
    args = json.loads(argument or "{}")
    updates = [p for p in (args.get("updatePaths") or []) if p and os.path.exists(p)]
    for path in reversed(updates):
        if path not in sys.path:
            sys.path.insert(0, path)
    try:
        import yt_dlp  # noqa: F401
        from yt_dlp.version import __version__  # noqa: F401
        return json.dumps({"ok": True, "origin": _yt_dlp_origin()})
    except Exception as error:  # broken or incompatible update
        for name in [m for m in sys.modules
                     if m in ("yt_dlp", "yt_dlp_ejs") or m.startswith(("yt_dlp.", "yt_dlp_ejs."))]:
            del sys.modules[name]
        for path in updates:
            if path in sys.path:
                sys.path.remove(path)
        import yt_dlp  # noqa: F401
        return json.dumps({"ok": False, "origin": "bundled", "error": str(error)})


def versions(token, _argument):
    from yt_dlp.version import __version__ as yt_dlp_version
    # Only *find* the plugin: importing it here would register its provider a
    # second time when yt-dlp's own plugin loader imports it.
    import importlib.util
    plugins = []
    if importlib.util.find_spec("yt_dlp_plugins.extractor.ytjsc") is not None:
        plugins.append("apple-webkit-jsi")
    else:
        plugins.append("apple-webkit-jsi missing")
    ejs = None
    try:
        from importlib.metadata import version
        ejs = version("yt-dlp-ejs")
    except Exception:
        pass
    return json.dumps({
        "python": sys.version.split()[0],
        "yt_dlp": yt_dlp_version,
        "origin": _yt_dlp_origin(),
        "ejs": ejs,
        "plugins": plugins,
    })


# Never written into the .info.json: yt-dlp keeps the sign-in's cookies on
# each format ("cookies") and request headers next to the stream URLs.
_PRIVATE_FORMAT_KEYS = ("cookies", "http_headers")


def _clean_info(ydl, info):
    clean = ydl.sanitize_info(info, remove_private_keys=True)
    for key in _PRIVATE_FORMAT_KEYS:
        clean.pop(key, None)
    for fmt in clean.get("formats") or []:
        for key in _PRIVATE_FORMAT_KEYS:
            fmt.pop(key, None)
    for tracks in list((clean.get("subtitles") or {}).values()) + list((clean.get("automatic_captions") or {}).values()):
        for track in tracks or []:
            for key in _PRIVATE_FORMAT_KEYS:
                track.pop(key, None)
    return clean


def _subtitle_choices(info):
    """{lang: {url, ext}} for the captions the Mac would save (en, en-orig), VTT preferred."""
    chosen = {}
    for lang, sub in (info.get("requested_subtitles") or {}).items():
        if not sub or not sub.get("url"):
            continue
        chosen[lang] = {"url": sub["url"], "ext": sub.get("ext") or "vtt",
                        "headers": sub.get("http_headers") or {}}
    return chosen


def _download_hls_subtitles(token, ydl, info, subtitles, work_dir):
    """Captions served as an HLS playlist of WebVTT segments (Nebula): the
    URL is a playlist, not a .vtt file, so yt-dlp's native HLS downloader
    fetches and joins the segments here; Swift moves the file ("path")."""
    for lang, sub in (info.get("requested_subtitles") or {}).items():
        choice = subtitles.get(lang)
        if not choice:
            continue
        protocol = str(sub.get("protocol") or "")
        if not (protocol.startswith("m3u8") or ".m3u8" in (sub.get("url") or "")):
            continue
        path = os.path.join(work_dir, "subtitle.%s.%s" % (lang, sub.get("ext") or "vtt"))
        try:
            copy = dict(sub)
            copy.setdefault("http_headers", info.get("http_headers"))
            previous = ydl.params.get("concurrent_fragment_downloads")
            ydl.params["concurrent_fragment_downloads"] = 8   # many tiny segments
            try:
                ydl.dl(path, copy, subtitle=True)
            finally:
                ydl.params["concurrent_fragment_downloads"] = previous or 1
            if os.path.exists(path) and os.path.getsize(path) > 0:
                choice["path"] = path
        except Cancelled:
            raise
        except Exception as error:   # captions are extras; the video still downloads
            _emit(token, "log", line="WARNING: captions (%s) couldn't be downloaded: %s" % (lang, error))


def extract(token, argument):
    """Resolves one URL. Returns {"info": <info dict for .info.json>, "filename": <relative path>,
    "formats": [<chosen formats with url + headers>], "subtitles": {...}, "thumbnail": url}
    or, for playlists, {"playlist": {...}, "entries": [...]}."""
    from yt_dlp import YoutubeDL

    args = json.loads(argument)
    _emit(token, "stage", stage="fetchingInfo")
    params = _params(token, args)
    if args.get("flatPlaylist"):
        params["extract_flat"] = "in_playlist"
    with YoutubeDL(params) as ydl:
        info = ydl.extract_info(args["url"], download=False)
        if info is None:
            raise RuntimeError("ERROR: yt-dlp returned no information for this link")
        if info.get("_type") == "playlist" or (info.get("entries") is not None and not info.get("formats")):
            entries = [
                {"id": e.get("id"), "url": e.get("url") or e.get("webpage_url"), "title": e.get("title")}
                for e in (info.get("entries") or []) if e
            ]
            return json.dumps({"playlist": {"id": info.get("id"), "title": info.get("title")}, "entries": entries})

        filename = ydl.prepare_filename(info)
        requested = info.get("requested_formats") or [info]
        chosen = [_format_summary(f) for f in requested]
        subtitles = _subtitle_choices(info)
        if args.get("workDir"):
            _download_hls_subtitles(token, ydl, info, subtitles, args["workDir"])
        clean = _clean_info(ydl, info)

    info_path = None
    if args.get("workDir"):
        # Written here, not passed back: the full dict can be megabytes.
        info_path = os.path.join(args["workDir"], args.get("infoName") or "info.json")
        with open(info_path, "w", encoding="utf-8") as handle:
            json.dump(clean, handle, ensure_ascii=False)

    _emit(token, "stage", stage="resolved")
    return json.dumps({
        "infoPath": info_path,
        "id": info.get("id"),
        "title": info.get("title"),
        "uploader": info.get("uploader") or info.get("channel"),
        "duration": info.get("duration"),
        "filename": filename,
        "formats": chosen,
        "subtitles": subtitles,
        "thumbnail": info.get("thumbnail"),
        "extractor": info.get("extractor_key") or info.get("extractor"),
    }, ensure_ascii=False)


def feed(token, argument):
    """A flat list for Suggestions: a feed URL (subscriptions, home) or a
    ytsearchN: query. Only the fields the grid shows; never cookies."""
    import yt_dlp
    args = json.loads(argument or "{}")
    limit = int(args.get("limit") or 40)
    params = {
        "logger": _Logger(token),
        "noprogress": True,
        "quiet": True,
        "extract_flat": "in_playlist",
        "playlistend": limit,
        "ignoreerrors": True,
    }
    if args.get("cookieFile"):
        params["cookiefile"] = args["cookieFile"]
    _patch_solver()
    with yt_dlp.YoutubeDL(params) as ydl:
        info = ydl.extract_info(args["url"], download=False) or {}
    entries = []
    for entry in (info.get("entries") or [])[:limit]:
        if not entry or not entry.get("id"):
            continue
        thumbs = [t for t in (entry.get("thumbnails") or []) if t.get("url")]
        best = max(thumbs, key=lambda t: (t.get("width") or 0) * (t.get("height") or 0), default=None)
        entries.append({
            "id": entry.get("id"),
            "title": entry.get("title") or "",
            "channel": entry.get("channel") or entry.get("uploader") or "",
            "channelID": entry.get("channel_id") or "",
            "duration": entry.get("duration"),
            "timestamp": entry.get("timestamp"),
            "thumbnail": best.get("url") if best else None,
            "url": entry.get("url") or "",
            "liveStatus": entry.get("live_status"),
        })
    return json.dumps({"entries": entries})


def download(token, argument):
    """Fallback: lets yt-dlp download (and, without ffmpeg, not merge) in-process.
    Only used for formats Swift can't fetch itself. Returns the final file path."""
    from yt_dlp import YoutubeDL

    args = json.loads(argument)
    params = _params(token, args)
    final = {}

    def hook(d):
        if d.get("status") == "downloading":
            _emit(token, "progress",
                  downloaded=d.get("downloaded_bytes") or 0,
                  total=d.get("total_bytes") or d.get("total_bytes_estimate") or 0,
                  speed=d.get("speed") or 0,
                  fragmentIndex=d.get("fragment_index"), fragmentCount=d.get("fragment_count"))
        elif d.get("status") == "finished":
            final["path"] = d.get("filename")

    params["progress_hooks"] = [hook]
    params["format"] = args.get("format") or "best[ext=mp4][vcodec^=avc1]/best"
    # One stream at a time (Swift merges): no subtitles/thumbnail/info here,
    # and yt-dlp's own HLS downloader (no ffmpeg on the phone).
    params.update({"writesubtitles": False, "writeautomaticsub": False, "writethumbnail": False,
                   "hls_prefer_native": True, "noplaylist": True, "fixup": "never"})
    with YoutubeDL(params) as ydl:
        ydl.download([args["url"]])
    return json.dumps({"path": final.get("path")})
