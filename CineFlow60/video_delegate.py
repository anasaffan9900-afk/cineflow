"""Custom MX Player-style folder, grid, and list item delegates for CineFlow 60."""

from __future__ import annotations

from pathlib import Path

from PySide6.QtCore import QPoint, QRect, QSize, Qt
from PySide6.QtGui import QColor, QFont, QFontMetrics, QPainter, QPainterPath, QPen, QPixmap
from PySide6.QtWidgets import QStyle, QStyledItemDelegate

ROLE_META = Qt.ItemDataRole.UserRole + 1


def format_duration_short(seconds: float) -> str:
    """Format duration cleanly for video card badges."""
    if not seconds or seconds <= 0:
        return ""
    total = int(seconds)
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}:{m:02d}:{s:02d}"
    return f"{m:02d}:{s:02d}"


def resolution_label(width: int, height: int) -> str:
    """Classify true video quality from width and height (handles widescreen cinema crops)."""
    if width >= 3600 or height >= 2000:
        return "4K"
    if width >= 1800 or height >= 1000:
        return "1080p"
    if width >= 1200 or height >= 680:
        return "720p"
    if width >= 800 or height >= 440:
        return "480p"
    if width >= 600 or height >= 340:
        return "360p"
    if height > 0:
        return f"{height}p"
    return ""


class VideoItemDelegate(QStyledItemDelegate):
    """Paints pitch-black AMOLED MX Player thumbnails, quality pills, NEW badges, and progress bars."""

    def __init__(self, parent=None) -> None:
        super().__init__(parent)
        self.view_mode = "grid"  # "grid", "list", or "folders"
        self._pix_cache: dict[str, QPixmap] = {}

    def set_view_mode(self, mode: str) -> None:
        if mode in ("list", "folders", "grid"):
            self.view_mode = mode
        else:
            self.view_mode = "grid"

    def clear_pixmap_cache(self) -> None:
        self._pix_cache.clear()

    def _get_pixmap(self, thumb_path: str) -> QPixmap | None:
        if not thumb_path or not Path(thumb_path).exists():
            return None
        pix = self._pix_cache.get(thumb_path)
        if pix is None:
            loaded = QPixmap(thumb_path)
            if not loaded.isNull():
                self._pix_cache[thumb_path] = loaded
                pix = loaded
        return pix

    @staticmethod
    def more_button_rect(option_rect: QRect, view_mode: str) -> QRect:
        """Return clickable 3-dot (⋮) hit rect inside an item card."""
        rect = option_rect.adjusted(5, 4, -5, -4)
        if view_mode in ("folders", "list"):
            return QRect(rect.right() - 34, rect.top() + (rect.height() - 28) // 2, 28, 28)
        return QRect(rect.right() - 28, rect.bottom() - 26, 24, 22)

    def _paint_more_dots(self, painter: QPainter, btn_rect: QRect, is_hover: bool) -> None:
        painter.save()
        if is_hover:
            p = QPainterPath()
            p.addRoundedRect(btn_rect, 6, 6)
            painter.fillPath(p, QColor(255, 255, 255, 22))
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor("#cbd5e1") if is_hover else QColor("#64748b"))
        cx = btn_rect.center().x()
        cy = btn_rect.center().y()
        for dy in (-5, 0, 5):
            painter.drawEllipse(QPoint(cx, cy + dy), 1.6, 1.6)
        painter.restore()

    def sizeHint(self, option, index) -> QSize:
        if self.view_mode == "folders":
            return QSize(max(360, option.rect.width() - 12), 78)
        if self.view_mode == "list":
            return QSize(max(360, option.rect.width() - 12), 92)
        return QSize(244, 214)

    def paint(self, painter: QPainter, option, index) -> None:
        data = index.data(ROLE_META)
        if not isinstance(data, dict):
            super().paint(painter, option, index)
            return

        painter.save()
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform, True)

        rect = option.rect.adjusted(5, 4, -5, -4)
        is_sel = bool(option.state & QStyle.StateFlag.State_Selected)
        is_hover = bool(option.state & QStyle.StateFlag.State_MouseOver)

        if self.view_mode == "folders":
            self._paint_folder_row(painter, rect, data, is_hover, is_sel)
            self._paint_more_dots(painter, self.more_button_rect(option.rect, self.view_mode), is_hover)
            painter.restore()
            return

        bg = QColor("#0c0f15")
        border = QColor("#1b2230")
        if is_hover:
            bg = QColor("#141923")
            border = QColor("#2a374f")
        if is_sel:
            bg = QColor("#0d2238")
            border = QColor("#2196f3")

        card_path = QPainterPath()
        card_path.addRoundedRect(rect, 10, 10)
        painter.fillPath(card_path, bg)
        painter.setPen(QPen(border, 1.4 if is_sel else 1.0))
        painter.drawPath(card_path)

        if self.view_mode == "list":
            self._paint_list_row(painter, rect, data)
        else:
            self._paint_grid_card(painter, rect, data)
        self._paint_more_dots(painter, self.more_button_rect(option.rect, self.view_mode), is_hover)

        painter.restore()

    def _paint_folder_row(self, painter: QPainter, rect: QRect, data: dict, is_hover: bool, is_sel: bool) -> None:
        bg = QColor("#090b10") if not (is_hover or is_sel) else QColor("#141a24")
        p = QPainterPath()
        p.addRoundedRect(rect, 10, 10)
        painter.fillPath(p, bg)
        if is_sel:
            painter.setPen(QPen(QColor("#2196f3"), 1.2))
            painter.drawPath(p)

        # Classic MX rounded dark-gray folder icon
        icon_rect = QRect(rect.left() + 12, rect.top() + 9, 64, 46)
        tab_path = QPainterPath()
        tab_path.addRoundedRect(QRect(icon_rect.left(), icon_rect.top() - 3, 26, 12), 4, 4)
        painter.fillPath(tab_path, QColor("#3e434b"))

        body_path = QPainterPath()
        body_path.addRoundedRect(icon_rect, 8, 8)
        painter.fillPath(body_path, QColor("#4a505a"))

        # Red NEW count circle badge on top-right of folder icon
        new_cnt = int(data.get("new_count", 0))
        if new_cnt > 0:
            badge_r = QRect(icon_rect.right() - 10, icon_rect.top() - 6, 20, 20)
            painter.setBrush(QColor("#ff3b5c"))
            painter.setPen(Qt.PenStyle.NoPen)
            painter.drawEllipse(badge_r)
            painter.setPen(QColor("#ffffff"))
            painter.setFont(QFont("Segoe UI", 8, QFont.Weight.Bold))
            painter.drawText(badge_r, Qt.AlignmentFlag.AlignCenter, str(new_cnt))

        text_left = icon_rect.right() + 16
        text_w = max(120, rect.right() - text_left - 44)
        is_active = bool(data.get("is_active", False))

        title_rect = QRect(text_left, rect.top() + 10, text_w, 24)
        painter.setFont(QFont("Segoe UI", 11, QFont.Weight.DemiBold))
        painter.setPen(QColor("#3b9bff") if is_active else QColor("#ffffff"))
        painter.drawText(title_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, data.get("folder_name", ""))

        cnt = int(data.get("count", 0))
        watched_cnt = int(data.get("watched_count", 0))
        next_up = str(data.get("next_up", "") or "")
        sub_txt = f"{cnt} {'video' if cnt == 1 else 'videos'}"
        if cnt > 1 and watched_cnt > 0:
            sub_txt += f"  •  {watched_cnt}/{cnt} Watched"
            if next_up:
                sub_txt += f"  •  Next: {next_up}"
        sub_rect = QRect(text_left, rect.top() + 34, text_w, 20)
        painter.setFont(QFont("Segoe UI", 9))
        painter.setPen(QColor("#94a3b8"))
        elided_sub = painter.fontMetrics().elidedText(sub_txt, Qt.TextElideMode.ElideRight, text_w)
        painter.drawText(sub_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, elided_sub)

        if cnt > 1 and watched_cnt > 0:
            ratio = max(0.04, min(1.0, watched_cnt / float(cnt)))
            bar_rect = QRect(text_left, rect.bottom() - 8, text_w, 3)
            painter.fillRect(bar_rect, QColor("#1e293b"))
            painter.fillRect(QRect(bar_rect.left(), bar_rect.top(), int(bar_rect.width() * ratio), 3), QColor("#2196f3"))

    def _paint_thumbnail(self, painter: QPainter, thumb_rect: QRect, data: dict) -> None:
        clip = QPainterPath()
        clip.addRoundedRect(thumb_rect, 7, 7)
        painter.save()
        painter.setClipPath(clip)

        painter.fillRect(thumb_rect, QColor("#12151c"))
        pix = self._get_pixmap(data.get("thumb_path", ""))
        if pix and not pix.isNull():
            scaled = pix.scaled(
                thumb_rect.size(),
                Qt.AspectRatioMode.KeepAspectRatioByExpanding,
                Qt.TransformationMode.SmoothTransformation,
            )
            sx = max(0, (scaled.width() - thumb_rect.width()) // 2)
            sy = max(0, (scaled.height() - thumb_rect.height()) // 3)
            painter.drawPixmap(thumb_rect.topLeft(), scaled, QRect(sx, sy, thumb_rect.width(), thumb_rect.height()))
        else:
            painter.setPen(QColor("#334155"))
            painter.setFont(QFont("Segoe UI", 16, QFont.Weight.Bold))
            painter.drawText(thumb_rect, Qt.AlignmentFlag.AlignCenter, "▶")

        # MX Red NEW badge (top-left) or WATCHED
        pos = float(data.get("pos", 0.0) or 0.0)
        dur = float(data.get("duration", 0.0) or 0.0)
        watched = bool(data.get("watched", False))
        if pos <= 10 and not watched:
            self._draw_pill(
                painter,
                thumb_rect.left() + 6,
                thumb_rect.top() + 6,
                "NEW",
                QColor(255, 59, 92, 235),
                QColor("#ffffff"),
            )
        elif watched:
            self._draw_pill(
                painter,
                thumb_rect.left() + 6,
                thumb_rect.top() + 6,
                "WATCHED",
                QColor(15, 23, 42, 215),
                QColor("#94a3b8"),
            )

        # Resolution pill (top-right)
        res = resolution_label(int(data.get("width", 0)), int(data.get("height", 0))) or data.get("ext", "")
        if res:
            rw = len(res) * 7 + 12
            self._draw_pill(
                painter,
                thumb_rect.right() - rw - 6,
                thumb_rect.top() + 6,
                res,
                QColor(16, 185, 129, 225),
                QColor("#ffffff"),
            )

        # Duration pill (bottom-right)
        dur_txt = format_duration_short(dur)
        if dur_txt:
            badge_w = max(44, len(dur_txt) * 7 + 12)
            self._draw_pill(
                painter,
                thumb_rect.right() - badge_w - 6,
                thumb_rect.bottom() - 24,
                dur_txt,
                QColor(0, 0, 0, 215),
                QColor("#ffffff"),
            )

        # MX-blue progress bar at bottom of thumbnail
        if dur > 0 and pos > 10:
            ratio = max(0.03, min(1.0, pos / dur))
            bar_h = 4
            bar_rect = QRect(thumb_rect.left(), thumb_rect.bottom() - bar_h + 1, thumb_rect.width(), bar_h)
            painter.fillRect(bar_rect, QColor(15, 23, 42, 220))
            fill_rect = QRect(bar_rect.left(), bar_rect.top(), int(bar_rect.width() * ratio), bar_h)
            painter.fillRect(fill_rect, QColor("#2196f3"))

        painter.restore()

    def _draw_pill(self, painter: QPainter, x: int, y: int, text: str, bg: QColor, fg: QColor) -> None:
        font = QFont("Segoe UI", 8, QFont.Weight.Bold)
        painter.setFont(font)
        fm = QFontMetrics(font)
        w = fm.horizontalAdvance(text) + 12
        h = 18
        r = QRect(x, y, w, h)
        p = QPainterPath()
        p.addRoundedRect(r, 4, 4)
        painter.fillPath(p, bg)
        painter.setPen(fg)
        painter.drawText(r, Qt.AlignmentFlag.AlignCenter, text)

    def _paint_grid_card(self, painter: QPainter, rect: QRect, data: dict) -> None:
        thumb_rect = QRect(rect.left() + 8, rect.top() + 8, rect.width() - 16, 126)
        self._paint_thumbnail(painter, thumb_rect, data)

        title_rect = QRect(rect.left() + 10, thumb_rect.bottom() + 7, rect.width() - 20, 36)
        title_font = QFont("Segoe UI", 9, QFont.Weight.DemiBold)
        painter.setFont(title_font)
        painter.setPen(QColor("#3b9bff") if data.get("is_current") else QColor("#ffffff"))
        painter.drawText(
            title_rect,
            Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignTop | Qt.TextFlag.TextWordWrap,
            data.get("display_name", data.get("name", "")),
        )

        sub_rect = QRect(rect.left() + 10, rect.bottom() - 22, max(80, rect.width() - 42), 18)
        sub_font = QFont("Segoe UI", 8)
        painter.setFont(sub_font)
        pos = float(data.get("pos", 0.0) or 0.0)
        if pos > 10:
            painter.setPen(QColor("#38bdf8"))
            sub = f"Resume {format_duration_short(pos)}  •  {data.get('size_str', '')}"
        else:
            painter.setPen(QColor("#94a3b8"))
            sub = f"{data.get('folder_name', '')}  •  {data.get('size_str', '')}"
        fm = QFontMetrics(sub_font)
        painter.drawText(sub_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, fm.elidedText(sub, Qt.TextElideMode.ElideRight, sub_rect.width()))

    def _paint_list_row(self, painter: QPainter, rect: QRect, data: dict) -> None:
        thumb_rect = QRect(rect.left() + 8, rect.top() + 6, 134, rect.height() - 12)
        self._paint_thumbnail(painter, thumb_rect, data)

        text_left = thumb_rect.right() + 14
        text_w = max(120, rect.right() - text_left - 42)

        title_rect = QRect(text_left, rect.top() + 10, text_w, 24)
        title_font = QFont("Segoe UI", 10, QFont.Weight.DemiBold)
        painter.setFont(title_font)
        painter.setPen(QColor("#3b9bff") if data.get("is_current") else QColor("#ffffff"))
        fm_t = QFontMetrics(title_font)
        painter.drawText(
            title_rect,
            Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
            fm_t.elidedText(data.get("display_name", data.get("name", "")), Qt.TextElideMode.ElideRight, text_w),
        )

        # MX-style green/blue format pills + size + folder
        px = text_left
        py = rect.top() + 38
        res = resolution_label(int(data.get("width", 0)), int(data.get("height", 0)))
        if res:
            self._draw_pill(painter, px, py, res, QColor("#10b981"), QColor("#ffffff"))
            px += QFontMetrics(QFont("Segoe UI", 8, QFont.Weight.Bold)).horizontalAdvance(res) + 18
        ext = data.get("ext", "")
        if ext:
            self._draw_pill(painter, px, py, ext, QColor("#0ea5e9"), QColor("#ffffff"))
            px += QFontMetrics(QFont("Segoe UI", 8, QFont.Weight.Bold)).horizontalAdvance(ext) + 20

        meta_rect = QRect(px, py, max(80, rect.right() - px - 12), 18)
        painter.setFont(QFont("Segoe UI", 8))
        painter.setPen(QColor("#94a3b8"))
        painter.drawText(meta_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, f"{data.get('folder_name', '')}  •  {data.get('size_str', '')}")

        pos = float(data.get("pos", 0.0) or 0.0)
        status_rect = QRect(text_left, rect.top() + 60, text_w, 18)
        painter.setFont(QFont("Segoe UI", 8, QFont.Weight.DemiBold))
        if pos > 10:
            painter.setPen(QColor("#38bdf8"))
            painter.drawText(status_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, f"Continue from {format_duration_short(pos)}")
        elif data.get("watched"):
            painter.setPen(QColor("#64748b"))
            painter.drawText(status_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, "Watched")
        else:
            painter.setPen(QColor("#ff3b5c"))
            painter.drawText(status_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, "NEW")
