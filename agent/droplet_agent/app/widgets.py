"""Small pieces the pages share: the look (colours, type, icons), cards, pebbles, buttons."""

from __future__ import annotations

import math
import os
import subprocess
import sys
from pathlib import Path

from PySide6.QtCore import QByteArray, QPointF, QRectF, QSize, Qt, QTimer
from PySide6.QtGui import (QColor, QFont, QFontDatabase, QGuiApplication, QIcon, QIconEngine, QPainter,
                           QPainterPath, QPalette, QPixmap)
from PySide6.QtWidgets import (QApplication, QCheckBox, QFrame, QHBoxLayout, QLabel, QPushButton, QSizePolicy,
                               QVBoxLayout, QWidget)

try:
    from PySide6.QtSvg import QSvgRenderer
except ImportError:      # icons fall back to the desktop's theme
    QSvgRenderer = None

ICON_THEMES = ("breeze", "breeze-dark", "Adwaita")
FONTS_DIR = Path(__file__).parent / "fonts"
BODY_FAMILY = "Plus Jakarta Sans"
HEAD_FAMILY = "Bricolage Grotesque"

# The look the owner chose (docs: SPEC in the design folder). Light by default; true black when the
# desktop is dark. Primary stays deep violet with white on it in both.
LIGHT = {
    "bg": "#FDFCFF", "glow1": "#EDE5FF", "glow2": "#FAE8F6",
    "card": "#FFFFFF", "edge": "#E7E1F8", "line": "#ECE7F9", "border": "#DFD7F7", "hover": "#F5F1FF",
    "text": "#1D1832", "text2": "#6A6385", "text3": "#48405F",
    "primary": "#7C3AED", "primary_hover": "#6D28D9", "primary_down": "#5B21B6", "on_primary": "#FFFFFF",
    "on": "#6B45DF", "act": "#7656E8", "chip": "#4A33A8",
    "pebble": "#ECE5FF", "pebble_icon": "#4A33A8", "pebble_off": "#F1EEF7", "pebble_off_icon": "#8D87A3",
    "pebble_file": "#F2EDFF",
    "warn": "#C2431E", "paused": "#FFF3E6", "paused_edge": "#F6D8B8", "paused_text": "#7A320A",
    "paused_text2": "#8A4A1F", "paused_pebble": "#FFE2C4",
    "switch_off": "#DCD6EA", "bubble_out": "#4A33A8", "disabled": "#B5AFC8", "away": "#B9B3CC",
}
DARK = {
    "bg": "#000000", "glow1": "#2B1661", "glow2": "#1A0F33",
    "card": "#111013", "edge": "#1F1D25", "line": "#1F1D25", "border": "#2A2733", "hover": "#1A1820",
    "text": "#F6F4FA", "text2": "#A6A2B3", "text3": "#CFCBDA",
    "primary": "#7C3AED", "primary_hover": "#8B5CF6", "primary_down": "#6D28D9", "on_primary": "#FFFFFF",
    "on": "#B497FF", "act": "#B497FF", "chip": "#C4B1FF",
    "pebble": "#22173F", "pebble_icon": "#C4B1FF", "pebble_off": "#18171C", "pebble_off_icon": "#6F6B7E",
    "pebble_file": "#1C1726",
    "warn": "#FF8A6B", "paused": "#1E140C", "paused_edge": "#3A2716", "paused_text": "#FFB27A",
    "paused_text2": "#D9A27A", "paused_pebble": "#3A2716",
    "switch_off": "#2A2733", "bubble_out": "#5B21B6", "disabled": "#55525F", "away": "#4A4656",
}
GOOD = LIGHT["primary"]      # the dot of a connected device
# text in those colours: one for a light window, one for a dark one, so it reads
TEXT = {"good": (LIGHT["on"], DARK["on"]), "warn": ("#9A4A12", DARK["paused_text"]),
        "bad": (LIGHT["warn"], DARK["warn"])}


def is_dark(widget: QWidget | None = None) -> bool:
    pal = widget.palette() if widget is not None else QGuiApplication.palette()
    return pal.color(QPalette.ColorRole.Window).lightness() < 128


def theme(widget: QWidget | None = None) -> dict:
    """The app's look. Asked of the app, not the widget: a style sheet's background changes a widget's
    own palette (a transparent list would look dark)."""
    return DARK if is_dark() else LIGHT


def text_color(tone: str, widget: QWidget | None = None) -> str:
    return TEXT[tone][1 if is_dark() else 0]


def palette(dark: bool) -> QPalette:
    """The app's colours, so dialogs, menus and fields match the pages."""
    t = DARK if dark else LIGHT
    pal = QPalette()
    roles = QPalette.ColorRole
    for role, color in ((roles.Window, t["bg"]), (roles.WindowText, t["text"]), (roles.Base, t["card"]),
                        (roles.AlternateBase, t["hover"]), (roles.Text, t["text"]), (roles.Button, t["card"]),
                        (roles.ButtonText, t["text"]), (roles.ToolTipBase, t["card"]),
                        (roles.ToolTipText, t["text"]), (roles.PlaceholderText, t["text2"]),
                        (roles.Highlight, t["primary"]), (roles.HighlightedText, "#FFFFFF"), (roles.Link, t["on"]),
                        (roles.LinkVisited, t["on"]), (roles.Mid, t["border"]), (roles.Dark, t["border"]),
                        (roles.Light, t["card"]), (roles.Midlight, t["line"]), (roles.Shadow, t["edge"]),
                        (roles.BrightText, "#FFFFFF")):
        pal.setColor(role, QColor(color))
    for role in (roles.WindowText, roles.Text, roles.ButtonText):
        pal.setColor(QPalette.ColorGroup.Disabled, role, QColor(t["disabled"]))
    return pal


def dark_palette() -> QPalette:
    return palette(True)


# --- motion ---
_REDUCE: list = []


def reduce_motion() -> bool:
    """Whether the desktop asks for less motion (GNOME, Plasma, macOS). Asked once."""
    if _REDUCE:
        return _REDUCE[0]
    off = os.environ.get("DROPLET_REDUCE_MOTION", "") not in ("", "0")

    def ask(cmd):
        try:
            return subprocess.run(cmd, capture_output=True, text=True, timeout=2).stdout.strip().lower()
        except (OSError, subprocess.SubprocessError):
            return ""
    if not off and sys.platform == "darwin":
        off = ask(["defaults", "read", "com.apple.universalaccess", "reduceMotion"]) == "1"
    elif not off and sys.platform.startswith("linux") and os.environ.get("QT_QPA_PLATFORM") != "offscreen":
        kde = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "kdeglobals"
        try:
            off = any(line.replace(" ", "") == "AnimationDurationFactor=0"
                      for line in kde.read_text(errors="replace").splitlines())
        except OSError:
            pass
        if not off and "gnome" in os.environ.get("XDG_CURRENT_DESKTOP", "").lower():
            off = ask(["gsettings", "get", "org.gnome.desktop.interface", "enable-animations"]) == "false"
    _REDUCE.append(off)
    return off


# --- type ---
def load_fonts() -> bool:
    """Bricolage Grotesque for headings, Plus Jakarta Sans for the rest, from the package (no download).
    False if they couldn't be loaded: then the desktop's font is used."""
    ok = True
    for f in sorted(FONTS_DIR.glob("*.ttf")):
        if QFontDatabase.addApplicationFont(str(f)) < 0:
            ok = False
    families = QFontDatabase.families()
    return ok and BODY_FAMILY in families and HEAD_FAMILY in families


def use_fonts(app: QApplication):
    if load_fonts():
        f = QFont(BODY_FAMILY)
        f.setPointSizeF(max(10.5, app.font().pointSizeF()))
        app.setFont(f)


def has_family(name: str) -> bool:
    return name in QFontDatabase.families()


def font(size_delta: float = 0, bold: bool = False, base: QFont | None = None) -> QFont:
    f = QFont(base or QApplication.font())
    if size_delta:
        f.setPointSizeF(max(6.0, f.pointSizeF() + size_delta))
    if bold:
        f.setWeight(QFont.Weight.Bold)
    return f


def heading_font(px: int) -> QFont:
    f = QFont(HEAD_FAMILY) if has_family(HEAD_FAMILY) else QFont(QApplication.font())
    f.setPixelSize(px)
    f.setWeight(QFont.Weight.ExtraBold)
    f.setLetterSpacing(QFont.SpacingType.AbsoluteSpacing, -0.8 if px >= 24 else -0.4)
    return f


# --- icons: line drawings from the design, coloured from the look at paint time ---
GLYPHS = {
    "devices": '<rect x="3" y="5" width="13" height="9" rx="1.5"/><rect x="17" y="8" width="5" height="11" '
               'rx="1.5"/><path d="M6 18h7"/>',
    "plus": '<path d="M12 5v14M5 12h14"/>',
    "message": '<path d="M4 5h16v11H9l-5 4z"/>',
    "download": '<path d="M12 4v11M7 10l5 5 5-5M5 20h14"/>',
    "settings": '<circle cx="12" cy="12" r="3"/><path d="M12 2v3M12 19v3M2 12h3M19 12h3M4.9 4.9l2.1 2.1M17 '
                '17l2.1 2.1M4.9 19.1L7 17M17 7l2.1-2.1"/>',
    "phone": '<rect x="7" y="2" width="10" height="20" rx="2.5"/><path d="M11 18h2"/>',
    "laptop": '<rect x="4" y="5" width="16" height="11" rx="2"/><path d="M2 19h20"/>',
    "monitor": '<rect x="3" y="5" width="18" height="12" rx="2"/><path d="M9 21h6"/>',
    "file-up": '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M12 17v-6M9 '
               '13l3-3 3 3"/>',
    "file": '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/>',
    "clipboard": '<rect x="6" y="4" width="12" height="17" rx="2"/><path d="M9 4h6v3H9z"/>',
    "bell": '<path d="M6 16V11a6 6 0 0 1 12 0v5l2 2H4z"/><path d="M10 21h4"/>',
    "pause": '<path d="M9 6v12M15 6v12"/>',
    "play": '<path d="M8 5l11 7-11 7z"/>',
    "check": '<path d="M5 12l5 5 9-10"/>',
    "x": '<path d="M6 6l12 12M18 6L6 18"/>',
    "link": '<path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 '
            '5.7 5.7l1-1"/>',
    "image": '<rect x="3" y="4" width="18" height="16" rx="2"/><circle cx="9" cy="10" r="2"/><path d="M21 '
             '17l-5-5-9 8"/>',
    "folder": '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>',
    "qr": '<rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect '
          'x="3" y="14" width="7" height="7" rx="1"/><path d="M14 14h3v3h-3zM17 20h4v-3"/>',
    "wifi": '<path d="M2 9a15 15 0 0 1 20 0M5 12.5a10 10 0 0 1 14 0M8.5 16a5 5 0 0 1 7 0"/><circle cx="12" '
            'cy="19.5" r="1"/>',
    "more": '<circle cx="5" cy="12" r="1.2"/><circle cx="12" cy="12" r="1.2"/><circle cx="19" cy="12" r="1.2"/>',
    "pencil": '<path d="M4 20h4L19 9l-4-4L4 16z"/><path d="M13 7l4 4"/>',
    "shield": '<path d="M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z"/>',
    "info": '<circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5v.5"/>',
    "unlink": '<path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 '
              '5.7M3 3l18 18"/>',
    "stop": '<rect x="6" y="6" width="12" height="12" rx="2"/>',
    "home": '<path d="M4 11l8-7 8 7v9a1 1 0 0 1-1 1h-4v-6h-6v6H5a1 1 0 0 1-1-1z"/>',
    "people": '<circle cx="9" cy="8" r="3.5"/><path d="M2.5 20a6.5 6.5 0 0 1 13 0M16 4.5a3.5 3.5 0 0 1 0 7M18 '
              '14a6 6 0 0 1 3.5 6"/>',
    "question": '<circle cx="12" cy="12" r="9"/><path d="M9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.7.3-1 .9-1 1.7M12 '
                '17v.5"/>',
    "refresh": '<path d="M4 12a8 8 0 1 0 3-6.3M4 4v5h5"/>',
}
# the desktop theme's names the pages ask for: the drawing for each
THEME_TO_GLYPH = {
    "smartphone": "phone", "phone": "phone", "computer": "monitor", "computer-laptop": "laptop",
    "list-add": "plus", "network-connect": "link", "mail-message": "message", "dialog-messages": "message",
    "mail-unread": "message", "mail-message-new": "message", "mail-send": "message",
    "folder-download": "download", "download": "download", "folder": "folder",
    "configure": "settings", "preferences-system": "settings", "settings-configure": "settings",
    "document-send": "file-up", "document-open": "file-up", "edit-paste": "clipboard",
    "preferences-desktop-notification-bell": "bell", "audio-volume-high": "bell",
    "media-playback-pause": "pause", "media-playback-start": "play", "media-playback-stop": "stop",
    "edit-select-all": "check", "checkbox": "check", "process-stop": "x", "dialog-cancel": "x",
    "internet-web-browser": "link", "applications-internet": "link", "emblem-web": "link",
    "edit-rename": "pencil", "document-edit": "pencil", "security-medium": "shield",
    "preferences-system-privacy": "shield", "dialog-password": "shield", "help-about": "info",
    "dialog-information": "info", "list-remove": "unlink", "edit-delete": "unlink",
    "overflow-menu": "more", "view-more-symbolic": "more", "application-menu": "more",
    "network-wireless": "wifi", "dialog-question": "question", "user-home": "home", "go-home": "home",
    "system-users": "people", "user-identity": "people", "contact-new": "people",
}


def pebble_path(r: QRectF) -> QPainterPath:
    """border-radius: 46% 54% 50% 50% / 60% 60% 40% 40%, a soft pebble that sits a little heavy."""
    x, y, w, h = r.x(), r.y(), r.width(), r.height()
    p = QPainterPath()
    p.moveTo(x + 0.46 * w, y)
    # each corner is a quarter of an ellipse: (centre x, centre y, radius x, radius y, start angle)
    for cx, cy, rx, ry, start in ((x + 0.46 * w, y + 0.6 * h, 0.54 * w, 0.6 * h, 90),
                                  (x + 0.5 * w, y + 0.6 * h, 0.5 * w, 0.4 * h, 0),
                                  (x + 0.5 * w, y + 0.6 * h, 0.5 * w, 0.4 * h, 270),
                                  (x + 0.46 * w, y + 0.6 * h, 0.46 * w, 0.6 * h, 180)):
        p.arcTo(QRectF(cx - rx, cy - ry, 2 * rx, 2 * ry), start, -90)
    p.closeSubpath()
    return p


_RENDERERS: dict = {}


def draw_glyph(p: QPainter, name: str, rect: QRectF, color: str, stroke: float = 1.9):
    if QSvgRenderer is None or name not in GLYPHS:
        return
    key = (name, color, stroke)
    r = _RENDERERS.get(key)
    if r is None:
        fill = color if name in ("more",) else "none"
        svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="{fill}" stroke="{color}" '
               f'stroke-width="{stroke}" stroke-linecap="round" stroke-linejoin="round">{GLYPHS[name]}</svg>')
        r = _RENDERERS[key] = QSvgRenderer(QByteArray(svg.encode()))
    r.render(p, rect)


class GlyphEngine(QIconEngine):
    """An icon drawn from GLYPHS in one of the look's colours (`role`), looked up when it's painted,
    so it follows light and dark. With `pebble`, on a pebble of that colour."""

    def __init__(self, name: str, role: str = "act", pebble: str | None = None, selected_role: str | None = None):
        super().__init__()
        self.name, self.role, self.pebble, self.selected_role = name, role, pebble, selected_role

    def clone(self):
        return GlyphEngine(self.name, self.role, self.pebble, self.selected_role)

    def paint(self, p: QPainter, rect, mode, state):
        t = theme()
        r = QRectF(rect)
        p.save()
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        if self.pebble:
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(t[self.pebble]))
            p.drawPath(pebble_path(r))
            side = r.width() * 0.46
            r = QRectF(r.center().x() - side / 2, r.center().y() - side / 2, side, side)
        role = self.role
        if mode == QIcon.Mode.Selected and self.selected_role:
            role = self.selected_role
        color = t["disabled"] if mode == QIcon.Mode.Disabled else t.get(role, role)
        draw_glyph(p, self.name, r, color)
        p.restore()

    def scaledPixmap(self, size, mode, state, scale):
        pm = QPixmap(QSize(max(1, round(size.width() * scale)), max(1, round(size.height() * scale))))
        pm.fill(Qt.GlobalColor.transparent)
        p = QPainter(pm)
        self.paint(p, pm.rect(), mode, state)
        p.end()
        pm.setDevicePixelRatio(scale)
        return pm

    def pixmap(self, size, mode, state):
        return self.scaledPixmap(size, mode, state, 1.0)


def glyph(name: str, role: str = "act", pebble: str | None = None, selected_role: str | None = None) -> QIcon:
    if QSvgRenderer is None or name not in GLYPHS:
        return QIcon()
    return QIcon(GlyphEngine(name, role, pebble, selected_role))


def use_icon_theme():
    """The bundled Qt doesn't know the desktop's icon theme: use Breeze (or Adwaita) if it's there.
    Droplet draws its own icons; the theme is for the few it doesn't (file types)."""
    if QIcon.themeName() not in ("", "hicolor", *ICON_THEMES):
        return   # the desktop told Qt its theme
    dirs = [Path(d) / "icons" for d in (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":")]
    dirs.insert(0, Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "icons")
    paths = [str(d) for d in dirs if d.is_dir()]
    QIcon.setThemeSearchPaths(paths + [p for p in QIcon.themeSearchPaths() if p not in paths])
    names = list(ICON_THEMES)
    if is_dark():
        names.insert(0, "breeze-dark")
    for name in names:
        if any((d / name / "index.theme").exists() for d in dirs):
            QIcon.setThemeName(name)
            return


def icon(*names: str, role: str = "act") -> QIcon:
    """Droplet's own drawing for the first name it has one for, else the desktop theme's icon."""
    for n in names:
        g = THEME_TO_GLYPH.get(n, n if n in GLYPHS else None)
        if g and QSvgRenderer is not None:
            return glyph(g, role)
    for n in names:
        if QIcon.hasThemeIcon(n):
            return QIcon.fromTheme(n)
    return QIcon()


def app_icon() -> QIcon:
    """The drop, from the tray's pixels."""
    from .. import tray
    ic = QIcon()
    for w, h, px in tray.load_pixmaps():
        pm = QPixmap()
        if pm.loadFromData(tray.png(w, h, px), "PNG"):
            ic.addPixmap(pm)
    if sys.platform == "darwin":
        # the Dock shows it large
        from .. import macos
        pm = QPixmap(str(macos.ICON_FILE))
        if not pm.isNull():
            ic.addPixmap(pm)
    return ic


def dot(color: str, size: int = 10) -> QPixmap:
    ratio = QGuiApplication.primaryScreen().devicePixelRatio() if QGuiApplication.primaryScreen() else 1
    pm = QPixmap(int(size * ratio), int(size * ratio))
    pm.setDevicePixelRatio(ratio)
    pm.fill(Qt.GlobalColor.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(QColor(color))
    p.drawEllipse(QRectF(1, 1, size - 2, size - 2))
    p.end()
    return pm


def device_glyph(os_name: str | None, phone: bool) -> str:
    if phone:
        return "phone"
    return "laptop" if (os_name or "") in ("windows", "macos", "darwin") else "monitor"


def device_icon(os_name: str | None, phone: bool, off: bool = False) -> QIcon:
    """The device's drawing on a pebble."""
    name = device_glyph(os_name, phone)
    if QSvgRenderer is None:
        if phone:
            return icon("smartphone", "phone", "multimedia-player")
        return icon("computer-laptop" if (os_name or "") == "windows" else "computer", "video-display")
    if off:
        return glyph(name, "pebble_off_icon", pebble="pebble_off")
    return glyph(name, "pebble_icon", pebble="pebble")


class Pebble(QWidget):
    """An icon tile: the drawing on a pebble. `tone` is "" (purple), "off" (not reachable), "file" or
    "paused". `set_level` fills it with water from the bottom, to how far a file has got; the water
    sloshes only while it's moving. It stays still when the desktop asks for less motion."""

    def __init__(self, name: str, size: int = 48, tone: str = ""):
        super().__init__()
        self.name, self.tone = name, tone
        self.level: float | None = None
        self.phase = 0.0
        self.setFixedSize(size, size)
        self.wave = QTimer(self)
        self.wave.setInterval(50)
        self.wave.timeout.connect(self._step)

    def set_glyph(self, name: str, tone: str | None = None):
        changed = name != self.name or (tone is not None and tone != self.tone)
        self.name = name
        if tone is not None:
            self.tone = tone
        if changed:
            self.update()

    def set_level(self, level: float | None, moving: bool = False):
        level = None if level is None else max(0.0, min(1.0, level))
        if level != self.level:
            self.level = level
            self.update()
        if moving and level is not None and not reduce_motion() and self.isVisible():
            if not self.wave.isActive():
                self.wave.start()
        else:
            self.wave.stop()

    def hideEvent(self, e):
        super().hideEvent(e)
        self.wave.stop()

    def _step(self):
        self.phase = (self.phase + 0.05) % 1.0
        self.update()

    def paintEvent(self, _e):
        t = theme(self)
        bg, fg = {"off": ("pebble_off", "pebble_off_icon"), "file": ("pebble_file", "pebble_icon"),
                  "paused": ("paused_pebble", "paused_text")}.get(self.tone, ("pebble", "pebble_icon"))
        r = QRectF(self.rect())
        shape = pebble_path(r)
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(QColor(t[bg]))
        p.drawPath(shape)
        if self.level is not None:
            # the water: a gentle wave at the level, clipped to the pebble
            top = r.bottom() - r.height() * (0.12 + 0.88 * self.level)
            amp = r.height() * 0.05
            water = QPainterPath()
            water.moveTo(r.left(), r.bottom())
            steps = 24
            for i in range(steps + 1):
                x = r.left() + r.width() * i / steps
                y = top + amp * math.sin(2 * math.pi * (i / steps + self.phase))
                water.lineTo(QPointF(x, y))
            water.lineTo(r.right(), r.bottom())
            water.closeSubpath()
            fill = QColor(t["primary"])
            fill.setAlphaF(0.55)
            p.setBrush(fill)
            p.drawPath(water.intersected(shape))
        side = r.width() * 0.46
        draw_glyph(p, self.name, QRectF(r.center().x() - side / 2, r.center().y() - side / 2, side, side),
                   "#FFFFFF" if self.level is not None and self.level > 0.55 else t[fg], 1.8)
        p.end()


class Switch(QCheckBox):
    """A check box drawn as a switch: the words on the left, the switch at the right edge."""

    W, H = 44, 26

    def __init__(self, text: str = ""):
        super().__init__(text)
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Fixed)

    def sizeHint(self):
        fm = self.fontMetrics()
        return QSize(fm.horizontalAdvance(self.text()) + self.W + 24, max(self.H + 12, fm.height() + 12))

    def minimumSizeHint(self):
        return QSize(self.W + 40, self.H + 12)

    def hitButton(self, pos):
        return self.rect().contains(pos)

    def paintEvent(self, _e):
        t = theme(self)
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        enabled = self.isEnabled()
        p.setPen(QColor(t["text"] if enabled else t["disabled"]))
        text_rect = self.rect().adjusted(0, 0, -(self.W + 16), 0)
        p.drawText(text_rect, int(Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft),
                   self.fontMetrics().elidedText(self.text(), Qt.TextElideMode.ElideRight, text_rect.width()))
        track = QRectF(self.width() - self.W - 2, (self.height() - self.H) / 2, self.W, self.H)
        on = self.isChecked()
        color = QColor(t["primary"] if on else t["switch_off"])
        if not enabled:
            color.setAlphaF(0.45)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(color)
        p.drawRoundedRect(track, self.H / 2, self.H / 2)
        knob = self.H - 6
        x = track.right() - knob - 3 if on else track.left() + 3
        p.setBrush(QColor("#FFFFFF"))
        p.drawEllipse(QRectF(x, track.top() + 3, knob, knob))
        if self.hasFocus():
            ring = QColor(t["primary"])
            ring.setAlphaF(0.4)
            p.setPen(ring)
            p.setBrush(Qt.BrushStyle.NoBrush)
            p.drawRoundedRect(track.adjusted(-2, -2, 2, 2), self.H / 2 + 2, self.H / 2 + 2)
        p.end()


class Tick(QCheckBox):
    """A round-cornered check box with a white tick on violet, for picking devices."""

    SIDE = 22

    def __init__(self, text: str = ""):
        super().__init__(text)
        self.setCursor(Qt.CursorShape.PointingHandCursor)

    def sizeHint(self):
        return QSize(self.SIDE + 4, self.SIDE + 4)

    def hitButton(self, pos):
        return self.rect().contains(pos)

    def paintEvent(self, _e):
        t = theme(self)
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        r = QRectF(2, (self.height() - self.SIDE) / 2, self.SIDE, self.SIDE)
        if self.isChecked():
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(t["primary"]))
        else:
            p.setPen(QColor(t["primary"] if self.underMouse() or self.hasFocus() else t["border"]))
            p.setBrush(QColor(t["card"]))
        p.drawRoundedRect(r.adjusted(0.75, 0.75, -0.75, -0.75), 7, 7)
        if self.isChecked():
            draw_glyph(p, "check", r.adjusted(4, 4, -4, -4), "#FFFFFF", 2.6)
        p.end()


class Logo(QWidget):
    """The drop with its two ripples, in violet."""

    def __init__(self, size: int = 32):
        super().__init__()
        self.setFixedSize(size, size)

    def paintEvent(self, _e):
        if QSvgRenderer is None:
            return
        svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 36 36"><path d="M17 9c4 6 8 10 8 15a8 8 0 0 '
               '1-16 0c0-5 4-9 8-15z" fill="#7C3AED"/><path d="M22 6a7 7 0 0 1 6 6M22 2a11 11 0 0 1 10 10" '
               'stroke="#7C3AED" stroke-width="2.2" fill="none" stroke-linecap="round"/></svg>')
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        QSvgRenderer(QByteArray(svg.encode())).render(p, QRectF(self.rect()))
        p.end()


class Backdrop(QWidget):
    """The window's background: near white (or black) with a soft violet glow at the top."""

    def paintEvent(self, _e):
        from PySide6.QtGui import QRadialGradient
        t = theme(self)
        p = QPainter(self)
        r = QRectF(self.rect())
        p.fillRect(r, QColor(t["bg"]))
        for cx, cy, rx, ry, color, stop in ((0.15, -0.10, 1.2, 0.6, t["glow1"], 0.6),
                                            (1.0, 0.0, 0.9, 0.5, t["glow2"], 0.55)):
            g = QRadialGradient(QPointF(0, 0), 1.0)
            c = QColor(color)
            g.setColorAt(0, c)
            c.setAlpha(0)
            g.setColorAt(stop, c)
            g.setColorAt(1, c)
            p.save()
            p.translate(r.width() * cx, r.height() * cy)
            p.scale(r.width() * rx, r.height() * ry)
            p.fillRect(QRectF(-2, -2, 4, 4), g)
            p.restore()
        p.end()


def label(text: str = "", *, size: float = 0, bold: bool = False, muted: bool = False, wrap: bool = False,
          selectable: bool = False) -> QLabel:
    lb = QLabel(text)
    if size or bold:
        lb.setFont(font(size, bold))
    if muted:
        lb.setProperty("muted", True)
    if wrap:
        lb.setWordWrap(True)
    if selectable:
        lb.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
    return lb


def title(text: str, px: int = 32) -> QLabel:
    lb = QLabel(text)
    lb.setObjectName("title")
    lb.setFont(heading_font(px))
    return lb


def primary(text: str, glyph_name: str | None = None) -> QPushButton:
    """The one button that matters on a screen: deep violet, white words."""
    b = QPushButton(text)
    b.setProperty("primary", True)
    b.setCursor(Qt.CursorShape.PointingHandCursor)
    if glyph_name:
        b.setIcon(glyph(glyph_name, "on_primary"))
    b.setDefault(False)
    b.setAutoDefault(False)
    return b


def button(text: str, icon_names=()) -> QPushButton:
    """A pill-shaped chip, with a violet icon."""
    b = QPushButton(text)
    if icon_names:
        b.setIcon(icon(*icon_names))
    b.setCursor(Qt.CursorShape.PointingHandCursor)
    b.setAutoDefault(False)
    return b


def quiet(b: QPushButton) -> QPushButton:
    """A chip without its border: words only, for a less important action."""
    b.setProperty("quiet", True)
    return b


class Card(QFrame):
    """A rounded white (or near black) box on the page's background."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setObjectName("card")
        self.setFrameShape(QFrame.Shape.NoFrame)
        self.setSizePolicy(QSizePolicy.Policy.Preferred, QSizePolicy.Policy.Maximum)


def hbox(*items, spacing: int = 8, margins=(0, 0, 0, 0)) -> QHBoxLayout:
    lay = QHBoxLayout()
    lay.setSpacing(spacing)
    lay.setContentsMargins(*margins)
    for it in items:
        if it is None:
            lay.addStretch(1)
        elif isinstance(it, int):
            lay.addSpacing(it)
        elif isinstance(it, QWidget):
            lay.addWidget(it)
        else:
            lay.addLayout(it)
    return lay


def vbox(*items, spacing: int = 8, margins=(0, 0, 0, 0)) -> QVBoxLayout:
    lay = QVBoxLayout()
    lay.setSpacing(spacing)
    lay.setContentsMargins(*margins)
    for it in items:
        if it is None:
            lay.addStretch(1)
        elif isinstance(it, int):
            lay.addSpacing(it)
        elif isinstance(it, QWidget):
            lay.addWidget(it)
        else:
            lay.addLayout(it)
    return lay


def icon_label(ic: QIcon, size: int) -> QLabel:
    lb = QLabel()
    lb.setPixmap(ic.pixmap(QSize(size, size)))
    lb.setFixedSize(size, size)
    return lb


def style_sheet(dark: bool) -> str:
    """What the system style doesn't do: cards, pills, the sidebar, the violet buttons."""
    t = DARK if dark else LIGHT
    return f"""
    QFrame#card {{ background: {t['card']}; border: 1px solid {t['edge']}; border-radius: 24px; }}
    QFrame#card[drop="true"] {{ border: 2px solid {t['primary']}; background: {t['hover']}; }}
    QFrame#card[selected="true"] {{ border: 2px solid {t['primary']}; }}
    QFrame#listrow {{ background: transparent; border: none; border-bottom: 1px solid {t['line']};
        border-radius: 0; }}
    QFrame#listrow[last="true"] {{ border-bottom: none; }}
    QFrame#sidebar {{ background: transparent; border: none; border-right: 1px solid {t['line']}; }}
    QListWidget#nav {{ background: transparent; border: none; outline: none; font-weight: 600;
        color: {t['text3']}; }}
    QListWidget#nav::item {{ padding: 0 10px; border-radius: 14px; margin: 1px 0; border: 1px solid transparent; }}
    QListWidget#nav::item:selected {{ background: {t['card']}; color: {t['text']}; border: 1px solid {t['edge']}; }}
    QListWidget#nav::item:hover:!selected {{ background: {t['hover']}; }}
    QListWidget#people {{ background: transparent; border: none; outline: none; }}
    QLabel {{ color: {t['text']}; background: transparent; }}
    QLabel[muted="true"] {{ color: {t['text2']}; }}
    QLabel#title {{ color: {t['text']}; }}
    QLabel#brand {{ color: {t['text']}; }}
    QLabel#state[tone="on"] {{ color: {t['on']}; font-weight: 700; }}
    QPushButton {{ background: {t['card']}; color: {t['chip']}; border: 1px solid {t['border']};
        border-radius: 18px; padding: 7px 14px; min-height: 20px; font-weight: 700; }}
    QPushButton:hover {{ background: {t['hover']}; }}
    QPushButton:pressed {{ background: {t['line']}; }}
    QPushButton:checked {{ background: {t['pebble']}; border-color: {t['primary']}; }}
    QPushButton:disabled {{ color: {t['disabled']}; border-color: {t['line']}; background: transparent; }}
    QPushButton:focus {{ border-color: {t['primary']}; }}
    QPushButton[quiet="true"] {{ border: 1px solid transparent; background: transparent; color: {t['text2']}; }}
    QPushButton[quiet="true"]:hover {{ background: {t['hover']}; color: {t['chip']}; }}
    QPushButton[primary="true"] {{ background: {t['primary']}; color: #FFFFFF; border: 1px solid {t['primary']};
        border-radius: 21px; padding: 10px 20px; font-weight: 800; }}
    QPushButton[primary="true"]:hover {{ background: {t['primary_hover']}; border-color: {t['primary_hover']}; }}
    QPushButton[primary="true"]:pressed {{ background: {t['primary_down']}; border-color: {t['primary_down']}; }}
    QPushButton[primary="true"]:focus {{ border: 2px solid {t['text'] if dark else t['primary_down']}; }}
    QPushButton[primary="true"]:disabled {{ background: {t['switch_off']}; color: {t['text2']};
        border-color: {t['switch_off']}; }}
    QToolButton {{ background: transparent; border: none; border-radius: 16px; padding: 6px; color: {t['text2']}; }}
    QToolButton:hover {{ background: {t['hover']}; }}
    QToolButton::menu-indicator {{ image: none; width: 0; }}
    QFrame#banner {{ background: {t['card']}; border: 1px solid {t['border']}; border-radius: 22px; }}
    QFrame#banner[tone="paused"] {{ background: {t['paused']}; border: 1px solid {t['paused_edge']}; }}
    QFrame#banner[tone="paused"] QLabel {{ color: {t['paused_text']}; }}
    QFrame#banner[tone="paused"] QLabel[muted="true"] {{ color: {t['paused_text2']}; }}
    QFrame#bubble_in {{ background: {t['card']}; border: 1px solid {t['edge']}; border-radius: 18px; }}
    QFrame#bubble_out {{ background: {t['bubble_out']}; border: none; border-radius: 18px; }}
    QFrame#bubble_out QLabel {{ color: #FFFFFF; }}
    QFrame#bubble_out QLabel[muted="true"] {{ color: rgba(255,255,255,0.78); }}
    QFrame#bubble_out QPushButton {{ background: rgba(255,255,255,0.14); color: #FFFFFF;
        border: 1px solid rgba(255,255,255,0.35); }}
    QScrollArea {{ background: transparent; border: none; }}
    QScrollArea > QWidget > QWidget {{ background: transparent; }}
    QScrollArea > QWidget#qt_scrollarea_viewport {{ background: transparent; }}
    QStackedWidget, QSplitter {{ background: transparent; }}
    QSplitter::handle {{ background: {t['line']}; width: 1px; }}
    QScrollBar:vertical {{ background: transparent; width: 10px; margin: 2px; }}
    QScrollBar::handle:vertical {{ background: {t['border']}; border-radius: 3px; min-height: 30px; }}
    QScrollBar::handle:vertical:hover {{ background: {t['text2']}; }}
    QScrollBar::add-line, QScrollBar::sub-line {{ height: 0; width: 0; }}
    QScrollBar::add-page, QScrollBar::sub-page {{ background: transparent; }}
    QLineEdit, QPlainTextEdit {{ background: {t['card']}; color: {t['text']}; border: 1px solid {t['border']};
        border-radius: 20px; padding: 9px 16px; selection-background-color: {t['primary']};
        selection-color: #FFFFFF; }}
    QPlainTextEdit {{ border-radius: 22px; padding: 8px 12px; }}
    QLineEdit:focus, QPlainTextEdit:focus {{ border: 1px solid {t['primary']}; }}
    QProgressBar {{ background: {t['line']}; border: none; border-radius: 3px; }}
    QProgressBar::chunk {{ background: {t['primary']}; border-radius: 3px; }}
    QCheckBox {{ color: {t['text']}; spacing: 10px; }}
    QCheckBox::indicator {{ width: 18px; height: 18px; border-radius: 6px; border: 1.5px solid {t['border']};
        background: {t['card']}; }}
    QCheckBox::indicator:checked {{ background: {t['primary']}; border-color: {t['primary']}; }}
    QCheckBox::indicator:hover {{ border-color: {t['primary']}; }}
    QGroupBox {{ background: {t['card']}; border: 1px solid {t['edge']}; border-radius: 24px;
        margin-top: 30px; padding: 8px 6px 4px 6px; font-weight: 700; }}
    QGroupBox::title {{ subcontrol-origin: margin; subcontrol-position: top left; left: 6px; top: 2px;
        padding: 0 4px; color: {t['text']}; }}
    QMenu {{ background: {t['card']}; color: {t['text']}; border: 1px solid {t['border']}; border-radius: 12px;
        padding: 6px; }}
    QMenu::item {{ padding: 8px 18px 8px 12px; border-radius: 8px; }}
    QMenu::item:selected {{ background: {t['hover']}; color: {t['text']}; }}
    QMenu::separator {{ height: 1px; background: {t['line']}; margin: 4px 8px; }}
    QMenu::icon {{ padding-left: 8px; }}
    QToolTip {{ background: {t['card']}; color: {t['text']}; border: 1px solid {t['border']}; padding: 6px 8px;
        border-radius: 8px; }}
    QStatusBar {{ background: transparent; color: {t['text2']}; }}
    QLabel#code {{ color: {t['on']}; }}
    QPushButton#choice {{ background: {t['card']}; border: 1px solid {t['border']}; border-radius: 22px;
        text-align: left; padding: 0; min-height: 76px; }}
    QPushButton#choice:hover, QPushButton#choice:focus {{ border: 2px solid {t['primary']}; }}
    QPushButton#segment {{ padding: 7px 16px; border-radius: 18px; border: 1px solid {t['border']}; }}
    QPushButton#segment:checked {{ background: {t['primary']}; color: #FFFFFF; border: 1px solid {t['primary']}; }}
    QLabel#badge {{ background: {t['pebble']}; color: {t['chip']}; border-radius: 10px; padding: 2px 10px;
        font-weight: 700; }}
    QLabel#badge[tone="paused"] {{ background: {t['paused']}; color: {t['paused_text']}; }}
    QMessageBox QLabel {{ color: {t['text']}; }}
    """
