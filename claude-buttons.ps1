# All non-switch parameters are named-only: a stray token from an unquoted path
# (-AddButton C:\My Temp\p.json) used to bind positionally and the script exited 0 having
# written nothing - a caller checking only the exit code reports success for a button
# that was never saved.
param(
    [switch]$SmokeTest,
    [Parameter(DontShow)][string]$PasteProbe = $null,
    [string]$AddButton,
    [string]$RemoveButton
)

# THERE IS NO TYPING PATH. Escape-SendKeys and its -EscapeProbe hook lived here and encoded
# text into synthetic keystrokes as a fallback for when the clipboard paste could not be
# confirmed. That fallback was the leak: it typed the correct text underneath whatever had
# actually landed in the box - often the user's own clipboard - and pressed Enter, sending
# both. Removing the fallback made the function dead code, and deleting it removes the whole
# class: this script now synthesises exactly two keystrokes, '^v' and '{ENTER}', and a test
# asserts that no third one appears.
# Claude Buttons - a slim button strip that docks onto the Claude desktop app's bottom bar.
# - Visible only when the Claude window itself is in the foreground
# - Click (or right-click) the vertical 3-dot kebab for the menu
#   (pin new button / language / hover tooltips / close panel)
# - Global buttons + buttons pinned to the currently displayed chat
# - buttons.json auto-reloads; all writes merge against a fresh file (atomic + retry, locked)
# - Buttons with "confirm": true require two clicks (Confirm?)
# - Per-chat buttons never auto-send (they only insert text)
# Errors are logged to %LOCALAPPDATA%\claude-buttons.log
# Requires Windows 10/11 built-in Windows PowerShell 5.1 (do not run under pwsh 7).

$ErrorActionPreference = 'Stop'
$CB_VERSION = '1.12.0'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# All C# in one compile (faster startup):
# - CkDpi: per-monitor DPI awareness (set BEFORE any window is created)
# - NoActivateForm: never takes focus, so keystrokes land in Claude
# - PillButton/GripHandle: owner-drawn with antialiasing (smooth pill corners)
# - CkWin: win32 helpers
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Windows.Forms;

// Centring a glyph is not the same as centring its string. DrawString centres the font's
// METRICS box - advance width plus the full line height - and icon fonts carry asymmetric
// side bearings and a lot of headroom above the ink, so a perfectly centred string draws a
// visibly off-centre picture (high and to one side inside its own button).
// Measure the ink once per glyph+font and shift by the difference. Cached, so the offscreen
// render happens once per icon for the life of the process, never on a paint.
public static class GlyphInk {
    static readonly Dictionary<string, PointF> cache = new Dictionary<string, PointF>();
    public static PointF Offset(string text, Font font) {
        if (string.IsNullOrEmpty(text) || font == null) return PointF.Empty;
        string key = text + "" + font.Name + "" + font.Size + "" + (int)font.Style;
        lock (cache) { PointF hit; if (cache.TryGetValue(key, out hit)) return hit; }
        PointF off = PointF.Empty;
        try {
            int n = Math.Max(48, (int)(font.Size * 6));
            using (var bmp = new Bitmap(n, n, PixelFormat.Format32bppArgb))
            using (var g = Graphics.FromImage(bmp)) {
                g.Clear(Color.Transparent);
                g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;
                using (var sf = new StringFormat()) {
                    sf.Alignment = StringAlignment.Center;
                    sf.LineAlignment = StringAlignment.Center;
                    sf.FormatFlags = StringFormatFlags.NoWrap;
                    g.DrawString(text, font, Brushes.White, new RectangleF(0, 0, n, n), sf);
                }
                var data = bmp.LockBits(new Rectangle(0, 0, n, n), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try {
                    int[] px = new int[n * n];
                    Marshal.Copy(data.Scan0, px, 0, px.Length);
                    int minX = n, maxX = -1, minY = n, maxY = -1;
                    for (int y = 0; y < n; y++) {
                        for (int x = 0; x < n; x++) {
                            // Alpha only: the glyph is white on transparent, and a low
                            // threshold keeps antialiased edges from skewing the bounds.
                            if ((px[y * n + x] >> 24 & 0xFF) > 24) {
                                if (x < minX) minX = x;
                                if (x > maxX) maxX = x;
                                if (y < minY) minY = y;
                                if (y > maxY) maxY = y;
                            }
                        }
                    }
                    if (maxX >= minX && maxY >= minY) {
                        // How far the ink's centre sits from the box's centre, negated.
                        off = new PointF((n - 1 - maxX - minX) / 2f, (n - 1 - maxY - minY) / 2f);
                    }
                } finally { bmp.UnlockBits(data); }
            }
        } catch { }
        lock (cache) { cache[key] = off; }
        return off;
    }
}

public static class CkDpi {
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    public static void Enable() {
        // powershell.exe's manifest may already declare system-DPI awareness, in which case
        // these calls fail harmlessly. We compute the real scale per-window at runtime anyway.
        try { if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) SetProcessDPIAware(); }
        catch { try { SetProcessDPIAware(); } catch {} }
    }
}

public class NoActivateForm : Form {
    public NoActivateForm() { this.DoubleBuffered = true; }
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get {
            CreateParams p = base.CreateParams;
            p.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
            return p;
        }
    }
}

// A no-activate window that is ALSO per-pixel-alpha layered (WS_EX_LAYERED). Its content
// comes from UpdateLayeredWindow (an ARGB bitmap), NOT normal painting: the background is
// truly transparent and click-through where alpha==0, while button pixels (alpha>0) stay
// clickable. Do NOT set Form.Opacity on these - that uses SetLayeredWindowAttributes, which
// is mutually exclusive with UpdateLayeredWindow.
public class LayeredForm : NoActivateForm {
    protected override CreateParams CreateParams {
        get {
            CreateParams p = base.CreateParams;
            p.ExStyle |= 0x00080000; // WS_EX_LAYERED
            return p;
        }
    }
}

public static class Layered {
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; public POINT(int x, int y) { X = x; Y = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int Cx, Cy; public SIZE(int x, int y) { Cx = x; Cy = y; } }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] public struct BLENDFUNCTION { public byte BlendOp, BlendFlags, SourceConstantAlpha, AlphaFormat; }
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr h);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr obj);
    // SetLastError: a failed push is otherwise completely silent - the bool return was
    // discarded, no exception was raised, so the strip simply stopped updating and the log
    // stayed clean. For a panel whose failure mode is "it disappeared", that silence is the
    // difference between a one-line config fix and an undiagnosable bug report.
    [DllImport("user32.dll", SetLastError = true)] static extern bool UpdateLayeredWindow(IntPtr h, IntPtr dst, ref POINT ppt, ref SIZE size, IntPtr src, ref POINT pptSrc, int crKey, ref BLENDFUNCTION blend, int flags);
    // Push a premultiplied-ARGB bitmap to the layered window at screen (x,y). This both
    // positions and shows the window, so it doubles as the reposition path.
    public static void Push(IntPtr hwnd, Bitmap bmp, int x, int y) {
        // Every handle is acquired INSIDE the try. GetHbitmap throws exactly when GDI is
        // under pressure (near the 10,000-handle per-process ceiling, or low memory) - and
        // acquiring the DCs before the try meant each such throw leaked two more handles.
        // That turns a transient glitch into a death spiral: the caller logs and the tick
        // keeps pushing, so the failure accelerates the condition that caused it, until
        // every GDI allocation in the process fails and the panel is dead until restarted.
        IntPtr screen = IntPtr.Zero, mem = IntPtr.Zero, hbmp = IntPtr.Zero, old = IntPtr.Zero;
        try {
            screen = GetDC(IntPtr.Zero);
            if (screen == IntPtr.Zero) return;
            mem = CreateCompatibleDC(screen);
            if (mem == IntPtr.Zero) return;
            hbmp = bmp.GetHbitmap(Color.FromArgb(0));
            old = SelectObject(mem, hbmp);
            var size = new SIZE(bmp.Width, bmp.Height);
            var src = new POINT(0, 0);
            var dst = new POINT(x, y);
            var blend = new BLENDFUNCTION { BlendOp = 0, BlendFlags = 0, SourceConstantAlpha = 255, AlphaFormat = 1 }; // AC_SRC_ALPHA
            if (!UpdateLayeredWindow(hwnd, screen, ref dst, ref size, mem, ref src, 0, ref blend, 2)) // ULW_ALPHA
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            if (mem != IntPtr.Zero && old != IntPtr.Zero) SelectObject(mem, old);
            if (hbmp != IntPtr.Zero) DeleteObject(hbmp);
            if (mem != IntPtr.Zero) DeleteDC(mem);
            if (screen != IntPtr.Zero) ReleaseDC(IntPtr.Zero, screen);
        }
    }
}

public class PillButton : Control {
    public Color Fill = Color.FromArgb(48, 47, 44);
    public Color HoverFill = Color.FromArgb(60, 58, 54);
    public Color DownFill = Color.FromArgb(70, 67, 62);
    // Active state for toggle buttons. Two constraints pull against each other: the fill must
    // separate from the bar (WCAG 1.4.11, 3:1) AND the label/glyph on top of it must stay
    // readable (1.4.3, 4.5:1). The old pairing satisfied only the first - a grey glyph on the
    // old fill measured 1.96:1, so the lit state was the LEAST legible state in the product,
    // and that is the state the shutdown power button uses to mean "this PC is armed to power
    // off". Darkening the fill alone breaks the state cue, so the foreground brightens too.
    public Color ToggleFill = Color.FromArgb(144, 102, 36);  // 3.30:1 vs the bar
    public Color ToggleFore = Color.FromArgb(255, 255, 255); // 5.11:1 on ToggleFill
    // State RINGS. A button sitting on the group flyout sits on a LIGHTER surface (46,45,43)
    // than the bar (29,29,28), which swallows every fill-based cue: the hover fill measures
    // 1.04:1 there and the toggle fill 2.69:1, and a flyout member is a 27px icon with no
    // label, so the fill is the only thing saying "this one is live".
    //
    // The fix is NOT a brighter fill. A fill that clears 3:1 against the flyout surface has to
    // reach about (120,117,112), and the icon glyph on top of it (168,168,168) then measures
    // 1.93:1 - the same trap the ToggleFill comment above describes, moved one control over.
    // A ring instead puts the required 3:1 on the component BOUNDARY, where WCAG 1.4.11 asks
    // for it, and leaves the fill dark enough for the glyph to stay readable.
    //
    // Color.Empty means "no ring", which is what every button on the bar uses - so the bar is
    // pixel-identical to before and only the flyout opts in.
    public Color HoverRing = Color.Empty;
    public Color DownRing = Color.Empty;
    public Color ToggleRing = Color.Empty;
    public Color Accent = Color.Empty; // border on per-chat buttons
    public bool Bold = false;          // draw the glyph with extra stroke weight (icons)
    public bool Glyph = false;         // the Text is an icon glyph, so centre its INK, not its metrics box
    bool toggled;
    public bool Toggled { get { return toggled; } set { toggled = value; Invalidate(); FireRepaint(); } }
    bool hover, down;
    // Fired whenever the visual state changes so the layered strip can recomposite
    // (a layered per-pixel-alpha window ignores normal WM_PAINT, so Invalidate() alone
    // is not enough - the owner must rebuild and push the ARGB bitmap).
    public event EventHandler Repaint;
    protected void FireRepaint() { var h = Repaint; if (h != null) h(this, EventArgs.Empty); }
    public PillButton() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
        Cursor = Cursors.Hand;
        // Expose an accessible role so a screen reader announces "button", not "client".
        // AccessibleName is set per-instance to the label (not the icon glyph).
        AccessibleRole = AccessibleRole.PushButton;
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); FireRepaint(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Invalidate(); FireRepaint(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { down = true; Invalidate(); FireRepaint(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); FireRepaint(); base.OnMouseUp(e); }
    protected override void OnTextChanged(EventArgs e) { Invalidate(); FireRepaint(); base.OnTextChanged(e); }
    // Force the hover/press highlight off (a tick-level safety net: WM_MOUSELEAVE can lag
    // on a layered window, so the panel also clears hover when the cursor leaves the rect).
    public void ClearHover() { if (hover || down) { hover = false; down = false; Invalidate(); FireRepaint(); } }
    static GraphicsPath RoundRect(Rectangle r, int rad) {
        int d = rad * 2;
        var p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);                 // top-left
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);         // top-right
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);  // bottom-right
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);         // bottom-left
        p.CloseFigure();
        return p;
    }
    // Which ring the current state asks for. Press outranks hover; a toggled button that is
    // ALSO being hovered/pressed shows the interaction ring, because that is the transient
    // state the user is asking about.
    // What the toggle keeps while it is pressed, measured rather than assumed: the amber DOT,
    // which is drawn under `if (toggled)` with no interaction test and so survives hover and
    // press alike. It does NOT keep its fill - the fill expression is
    // `down ? DownFill : (toggled ? ToggleFill : HoverFill)`, so DownFill outranks ToggleFill
    // and a pressed toggle is filled as a plain press. That is acceptable because the dot is
    // the non-colour cue the ON state actually relies on (WCAG 1.4.1), and it is still there;
    // the fill was never the load-bearing signal.
    Color StateRing() {
        if (down) return DownRing;
        if (hover) return HoverRing;
        if (toggled) return ToggleRing;
        return Color.Empty;
    }
    protected override void OnPaint(PaintEventArgs e) {
        var g = e.Graphics;
        g.Clear(BackColor);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        var rc = new Rectangle(0, 0, Width - 1, Height - 1);
        int rad = Math.Max(4, Height / 4);   // rounded corners, not a full pill/circle
        // Resting buttons have NO background - they sit transparent on the bar like Claude's
        // own toolbar icons. A rounded-corner highlight appears only on hover/press; a
        // toggled button stays highlighted so its "on" state is visible.
        if (hover || down || toggled) {
            Color f = down ? DownFill : (toggled ? ToggleFill : HoverFill);
            using (var path = RoundRect(rc, rad))
            using (var b = new SolidBrush(f)) g.FillPath(b, path);
        }
        // Per-chat accent: brighter + 2px so it clears WCAG 1.4.11 (3:1 non-text contrast).
        if (Accent != Color.Empty) {
            using (var path = RoundRect(rc, rad))
            using (var pen = new Pen(Accent, 2f)) g.DrawPath(pen, path);
        }
        // State ring LAST, so a live state still reads on a per-chat button - but INSET when an
        // accent is present, or it would land on the same rect at the same width and simply
        // erase it. See RenderTo for the geometry and the measured contrast ratios.
        Color ring = StateRing();
        if (ring != Color.Empty) {
            Rectangle rcRing = rc; int radRing = rad;
            if (Accent != Color.Empty) { rcRing = Rectangle.Inflate(rc, -3, -3); radRing = Math.Max(2, rad - 3); }
            using (var path = RoundRect(rcRing, radRing))
            using (var pen = new Pen(ring, 2f)) g.DrawPath(pen, path);
        }
        // Toggle-on gets a NON-COLOR cue (a bright left dot) so state isn't conveyed by fill alone.
        int textLeft = 0;
        if (toggled) {
            int dd = Math.Max(4, Height / 3);
            int dx = Math.Max(3, (Height - dd) / 2);
            using (var b = new SolidBrush(Color.FromArgb(236, 200, 130)))
                g.FillEllipse(b, dx, (Height - dd) / 2, dd, dd);
            textLeft = dx + dd;
        }
        TextRenderer.DrawText(g, Text, Font, new Rectangle(textLeft, 0, Width - textLeft, Height),
            toggled ? ToggleFore : ForeColor,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
    }
    // Composite this button onto a transparent ARGB surface at (ox,oy). The whole
    // button rect is painted at alpha=1: invisible on any background, but non-zero
    // alpha means the layered window still hit-tests (and hovers) there, so the button
    // is fully clickable without a visible box. Glyph/hover/accent draw at full alpha.
    public void RenderTo(Graphics g, int ox, int oy) {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var hit = new SolidBrush(Color.FromArgb(1, 0, 0, 0)))
            g.FillRectangle(hit, new Rectangle(ox, oy, Width, Height));
        // Horizontal only: filling at Width-1 left the highlight a pixel short on its RIGHT,
        // which is invisible on the bar but shows as lopsided padding inside the group flyout.
        // Height keeps its -1 - the vertical was already correct and changing it moved the
        // bottom edge into the flyout's border.
        var rcFill = new Rectangle(ox, oy, Width, Height - 1);
        var rcEdge = new Rectangle(ox, oy, Width - 1, Height - 1);
        int rad = Math.Max(4, Height / 4);
        if (hover || down || toggled) {
            Color f = down ? DownFill : (toggled ? ToggleFill : HoverFill);
            using (var path = RoundRect(rcFill, rad))
            using (var b = new SolidBrush(Color.FromArgb(255, f))) g.FillPath(b, path);
        }
        if (Accent != Color.Empty) {
            using (var path = RoundRect(rcEdge, rad))
            using (var pen = new Pen(Accent, 2f)) g.DrawPath(pen, path);
        }
        // The flyout composites through THIS path, not OnPaint, so the ring has to be drawn
        // here too or the whole fix is invisible exactly where it was needed.
        //
        // INSET by 3px whenever an accent is drawn. Both used to draw on rcEdge at 2f with the
        // ring second, so on a flyout member belonging to a chat, ANY hover/press/toggle painted
        // the ring straight over the accent and the per-chat cue vanished - at precisely the
        // moment the user was about to click it. Rendered offscreen and sampled pre-fix, the
        // outer edge pixel was the RING (236,200,130): the accent was simply not there.
        //
        // 3px, not 1px, because ring and accent are near-indistinguishable from EACH OTHER -
        // ring vs accent 198,146,78 measures 1.37:1 hover, 1.50:1 press, 1.73:1 toggle, all far
        // under 3:1 - so touching bands would read as one thick border. At 3px the pure accent
        // pixel sits at x=0 and the pure ring pixel at x=3. There is NO pure-fill pixel between
        // them: a 2f antialiased pen bleeds into its neighbours, so the two intervening pixels
        // are blends (measured, at every inset from 2 to 5 - do not claim a gap here).
        //
        // What carries WCAG 1.4.11 is that each band still meets 3:1 against the surface it
        // reads against. The ring's inner neighbour is the fill:
        //   hover  ring 134,131,124 on hover  fill 56,55,52   3.15:1
        //   press  ring 196,191,181 on press  fill 62,61,58   5.93:1
        //   toggle ring 236,200,130 on toggle fill 144,102,36 3.20:1
        // and the accent keeps its own 4.99:1 against the flyout surface 46,45,43, unchanged.
        Color ring2 = StateRing();
        if (ring2 != Color.Empty) {
            Rectangle rcRing = rcEdge; int radRing = rad;
            if (Accent != Color.Empty) { rcRing = Rectangle.Inflate(rcEdge, -3, -3); radRing = Math.Max(2, rad - 3); }
            using (var path = RoundRect(rcRing, radRing))
            using (var pen = new Pen(Color.FromArgb(255, ring2), 2f)) g.DrawPath(pen, path);
        }
        int textLeft = 0;
        if (toggled) {
            int dd = Math.Max(4, Height / 3);
            int dx = Math.Max(3, (Height - dd) / 2);
            using (var b = new SolidBrush(Color.FromArgb(236, 200, 130)))
                g.FillEllipse(b, ox + dx, oy + (Height - dd) / 2, dd, dd);
            textLeft = dx + dd;
        }
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;
        using (var sf = new StringFormat()) {
            sf.Alignment = StringAlignment.Center;
            sf.LineAlignment = StringAlignment.Center;
            sf.FormatFlags = StringFormatFlags.NoWrap;
            var rect = new RectangleF(ox + textLeft, oy, Width - textLeft, Height);
            // Optically centre the glyph, not its metrics box. Icon glyphs are drawn as a
            // picture, so their INK is what has to sit in the middle of the button; text
            // labels are read as text and keep their baseline/advance centring.
            if (Glyph) {
                var ink = GlyphInk.Offset(Text, Font);
                rect.Offset(ink.X, ink.Y);
            }
            using (var b = new SolidBrush(toggled ? ToggleFore : ForeColor)) {
                if (Bold) {
                    // Faux-bold: redraw the glyph at sub-pixel offsets to thicken strokes
                    // without enlarging the icon (Segoe Fluent Icons has no bold weight).
                    float o = 0.3f;
                    float[] dx = { -o, o, 0, 0 };
                    float[] dy = { 0, 0, -o, o };
                    for (int k = 0; k < 4; k++)
                        g.DrawString(Text, Font, b, new RectangleF(rect.X + dx[k], rect.Y + dy[k], rect.Width, rect.Height), sf);
                }
                g.DrawString(Text, Font, b, rect, sf);
            }
        }
    }
}

// The menu button: a vertical 3-dot kebab that is visually IDENTICAL to an icon
// PillButton (same square size, hover/press highlight, and white dots) - it just draws
// dots instead of a glyph and opens the menu instead of sending text.
// The group flyout: a pill of member buttons ABOVE the group button, joined to it by a stem so
// the two read as one shape (a T) rather than a popup that happens to be nearby. Drawn as a
// single unioned path on a per-pixel-alpha layered window, so the "one outline" is literal.
// Near a pane edge the pill shifts and the stem lands off-centre - a T becomes a corner shape.
public class FlyoutSurface : Control {
    public Color Surface = Color.FromArgb(46, 45, 43);
    public Color EdgeColor = Color.FromArgb(78, 75, 70);
    public int StemLeft, StemWidth, StemTop;   // where the group button sits, in flyout coords
    // Vertical bars rotate the whole thing 90 degrees: the pill is a column beside the button
    // and the stem runs horizontally back to it. Same T, laid on its side.
    public bool Vertical = false;
    public bool StemOnRight = false;   // the stem leaves the pill's RIGHT edge (bar is to the right)
    public int PillWidth;              // width of the member column
    public int StemY, StemHeight;      // the stem's vertical extent, in flyout coords
    // ONE corner radius for the whole silhouette, set to the button hover's radius. Deriving it
    // from each part's own height gave the pill, the stem and the hover highlight three
    // different roundings, so the member row read as blobbier than the button it hangs off.
    public int Rad = 6;
    public int BottomPad;                      // transparent margin so the stem's rounded corner is not clipped
    public int PillHeight;
    public FlyoutSurface() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
    }
    static void AddRound(GraphicsPath p, RectangleF r, float rad) {
        float d = rad * 2;
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
    }
    // Square top, rounded bottom. The stem's top corners sit UNDER the pill, so rounding them
    // pinched the silhouette into a waist where the two shapes met.
    static void AddRoundBottom(GraphicsPath p, RectangleF r, float rad) {
        float d = rad * 2;
        p.AddLine(r.X, r.Y, r.Right, r.Y);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
    }
    // Square on the edge that tucks under the pill, rounded on the outer edge. Rounding the
    // tucked corners pinched the silhouette into a waist where the two shapes meet.
    // Both traverse CLOCKWISE, like AddRound and AddRoundBottom. FillMode.Winding cancels
    // overlapping regions that run in opposite directions, so a sub-path wound the other way
    // punches a hole through the union exactly where the stem is supposed to fuse to the pill.
    static void AddRoundRight(GraphicsPath p, RectangleF r, float rad) {
        float d = rad * 2;
        p.AddLine(r.X, r.Y, r.Right - rad, r.Y);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddLine(r.Right - rad, r.Bottom, r.X, r.Bottom);
        p.CloseFigure();
    }
    static void AddRoundLeft(GraphicsPath p, RectangleF r, float rad) {
        float d = rad * 2;
        p.AddLine(r.X + rad, r.Y, r.Right, r.Y);
        p.AddLine(r.Right, r.Y, r.Right, r.Bottom);
        p.AddLine(r.Right, r.Bottom, r.X + rad, r.Bottom);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.CloseFigure();
    }
    // Union of pill + stem. Drawn a half pixel in from the bitmap edge, or the antialiased
    // outer edge falls outside the bitmap and the border looks shaved off on one side.
    public GraphicsPath BuildShape(float inset) {
        var path = new GraphicsPath(FillMode.Winding);
        float o = inset + 0.5f;
        float rad = Rad;
        float bottom = Height - BottomPad;
        if (Vertical) {
            // One member: a plain rounded rectangle, no junction to pinch.
            if (Math.Abs(StemHeight - Height) <= 1) {
                AddRound(path, new RectangleF(o, o, Width - 2 * o, Height - 2 * o), rad);
                return path;
            }
            float pw = PillWidth;
            float px = StemOnRight ? o : (Width - pw + o);
            AddRound(path, new RectangleF(px, o, pw - 2 * o, Height - 2 * o), rad);
            float stemRad = Math.Max(4, rad);
            if (StemOnRight) {
                float sxr = pw - rad;                       // overlap into the pill so they fuse
                AddRoundRight(path, new RectangleF(sxr, StemY + o, (Width - o) - sxr, StemHeight - 2 * o), stemRad);
            } else {
                float sxl = Width - pw + rad;
                AddRoundLeft(path, new RectangleF(o, StemY + o, sxl - o, StemHeight - 2 * o), stemRad);
            }
            return path;
        }
        // Same width (a single member) is one plain rounded rectangle - there is no junction to
        // pinch, and building it as a union produced a visible seam.
        if (Math.Abs(StemWidth - Width) <= 1) {
            AddRound(path, new RectangleF(o, o, Width - 2 * o, bottom - 2 * o), rad);
            return path;
        }
        AddRound(path, new RectangleF(o, o, Width - 2 * o, PillHeight - 2 * o), rad);
        // Overlap up into the pill so the two fuse. Kept independent of the radius: shrinking
        // the corner must not also shrink the join, or a sharper look reopens the seam.
        float stemTop = PillHeight - Math.Max(6f, rad);
        AddRoundBottom(path, new RectangleF(StemLeft + o, stemTop,
                                           StemWidth - 2 * o, (bottom - o) - stemTop), rad);
        return path;
    }
    public GraphicsPath BuildShape() { return BuildShape(0f); }
    public void RenderTo(Graphics g, int ox, int oy) {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        var st = g.Save();
        g.TranslateTransform(ox, oy);
        // Outline by inflation, NOT by stroking the union: stroking draws both sub-shapes'
        // outlines including the internal edge where pill meets stem, which reads as a seam
        // through the middle. Filling the border colour and then the surface inset by 1px
        // leaves only the outer silhouette.
        using (var outer = BuildShape(0f))
        using (var inner = BuildShape(1f)) {
            using (var b = new SolidBrush(EdgeColor)) g.FillPath(b, outer);
            using (var b2 = new SolidBrush(Surface)) g.FillPath(b2, inner);
        }
        g.Restore(st);
    }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(BackColor);
        RenderTo(e.Graphics, 0, 0);
    }
}

public class GripHandle : Control {
    public Color DotColor = Color.White;
    public Color HoverFill = Color.FromArgb(48, 48, 47);
    public Color DownFill = Color.FromArgb(58, 58, 56);
    bool hover, down;
    public event EventHandler Repaint;
    protected void FireRepaint() { var h = Repaint; if (h != null) h(this, EventArgs.Empty); }
    public GripHandle() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
        Cursor = Cursors.Hand;
        AccessibleRole = AccessibleRole.ButtonDropDown;
        AccessibleName = "Claude Buttons menu";
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); FireRepaint(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Invalidate(); FireRepaint(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { down = true; Invalidate(); FireRepaint(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); FireRepaint(); base.OnMouseUp(e); }
    public void ClearHover() { if (hover || down) { hover = false; down = false; Invalidate(); FireRepaint(); } }
    static GraphicsPath RoundRect(Rectangle r, int rad) {
        int d = rad * 2;
        var p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    // Shared face draw (used by both normal and layered rendering), matching PillButton.
    void DrawFace(Graphics g, int ox, int oy) {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        if (hover || down) {
            // Width (not Width-1) to match PillButton's highlight exactly - otherwise the
            // kebab's hover box is a pixel narrower than every button next to it.
            var rc = new Rectangle(ox, oy, Width, Height - 1);
            int rad = Math.Max(4, Height / 4);
            Color f = down ? DownFill : HoverFill;
            using (var path = RoundRect(rc, rad))
            using (var b = new SolidBrush(Color.FromArgb(255, f))) g.FillPath(b, path);
        }
        // Match the icon glyphs exactly: same soft-grey, and each dot is drawn with the SAME
        // faux-bold stacking (center + 4 sub-pixel offsets) so its edges are reinforced and it
        // reads as solid/bright as a glyph stroke, not a faded single-pass circle.
        float d = Math.Max(1.8f, Height / 12f);
        // Centre on the PIXEL grid, not the box edge. A 27px button covers pixels 0..26, whose
        // centre is 13 - not 13.5. Rounding to the box centre biased the dots half a pixel down
        // and right, which showed up as the kebab sitting a row lower than every glyph beside it.
        float cx = ox + (Width - 1) / 2f, cy = oy + (Height - 1) / 2f, vgap = d * 2f;
        float o = 0.3f;
        float[] dx = { 0f, -o, o, 0f, 0f };
        float[] dy = { 0f, 0f, 0f, -o, o };
        using (var b = new SolidBrush(DotColor)) {
            for (int row = -1; row <= 1; row++) {   // vertical 3-dot kebab
                float y = cy + row * vgap;
                for (int k = 0; k < 5; k++)
                    g.FillEllipse(b, cx - d / 2f + dx[k], y - d / 2f + dy[k], d, d);
            }
        }
    }
    protected override void OnPaint(PaintEventArgs e) { e.Graphics.Clear(BackColor); DrawFace(e.Graphics, 0, 0); }
    // Composite onto a transparent ARGB surface at (ox,oy); the full rect is painted at
    // alpha=1 so it stays clickable while invisible (see PillButton).
    public void RenderTo(Graphics g, int ox, int oy) {
        using (var hit = new SolidBrush(Color.FromArgb(1, 0, 0, 0)))
            g.FillRectangle(hit, new Rectangle(ox, oy, Width, Height));
        DrawFace(g, ox, oy);
    }
}

// Dark menu theme in the app's warm colors
public class CkColors : ProfessionalColorTable {
    static Color bg = Color.FromArgb(40, 39, 37);
    static Color hi = Color.FromArgb(62, 60, 56);
    public override Color ToolStripDropDownBackground { get { return bg; } }
    public override Color ImageMarginGradientBegin { get { return bg; } }
    public override Color ImageMarginGradientMiddle { get { return bg; } }
    public override Color ImageMarginGradientEnd { get { return bg; } }
    public override Color MenuItemSelected { get { return hi; } }
    public override Color MenuItemSelectedGradientBegin { get { return hi; } }
    public override Color MenuItemSelectedGradientEnd { get { return hi; } }
    public override Color MenuItemPressedGradientBegin { get { return hi; } }
    public override Color MenuItemPressedGradientMiddle { get { return hi; } }
    public override Color MenuItemPressedGradientEnd { get { return hi; } }
    public override Color MenuItemBorder { get { return hi; } }
    public override Color MenuBorder { get { return Color.FromArgb(78, 75, 70); } }
    public override Color SeparatorDark { get { return Color.FromArgb(72, 69, 64); } }
    public override Color SeparatorLight { get { return bg; } }
    public override Color CheckBackground { get { return hi; } }
    public override Color CheckSelectedBackground { get { return hi; } }
    public override Color CheckPressedBackground { get { return hi; } }
}
public class CkRenderer : ToolStripProfessionalRenderer {
    public CkRenderer() : base(new CkColors()) {}
    // Paint the background ourselves - the color table is not always honored for open/selected items
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
        Color f = (e.Item.Selected || e.Item.Pressed) ? Color.FromArgb(62, 60, 56) : Color.FromArgb(40, 39, 37);
        using (var b = new SolidBrush(f))
            e.Graphics.FillRectangle(b, new Rectangle(Point.Empty, e.Item.Size));
    }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        // Honour a ForeColor the ITEM set on itself. This renderer is installed globally via
        // ToolStripManager.Renderer and a ContextMenuStrip defaults to ManagerRenderMode, so
        // overwriting unconditionally repainted every colour-picker swatch in the same grey:
        // the picker that exists to show you the colour showed none of them, and the only way
        // to see what you had chosen was to apply it and reopen the menu.
        //
        // "Set on itself" is the test, not "non-empty": ToolStripItem.ForeColor inherits from
        // its owner and comes back as the ambient default rather than Color.Empty, so a plain
        // check for Empty would never fire. Anything still on the ambient default keeps the
        // theme colour; a disabled item is always greyed, since an unusable item must not
        // advertise itself in full colour.
        Color own = e.Item.ForeColor;
        bool custom = own != Color.Empty
                   && own != Control.DefaultForeColor
                   && own != SystemColors.ControlText;
        if (custom && e.Item.Enabled) e.TextColor = own;
        else e.TextColor = e.Item.Enabled ? Color.FromArgb(214, 210, 202) : Color.FromArgb(130, 127, 120);
        base.OnRenderItemText(e);
    }
    protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e) {
        e.ArrowColor = Color.FromArgb(214, 210, 202);
        base.OnRenderArrow(e);
    }
}

public class CkWin {
    public struct RECT { public int Left, Top, Right, Bottom; }
    delegate bool EnumProc(IntPtr h, IntPtr lp);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lp);
    [DllImport("user32.dll", CharSet=CharSet.Auto)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    public struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
    // Root top-level window currently at a screen point (what the user would actually see/click
    // there). Used to tell whether a pane's spot on Claude is visible or covered by another app.
    public static IntPtr RootAtPoint(int x, int y) {
        IntPtr h = WindowFromPoint(new POINT { X = x, Y = y });
        if (h == IntPtr.Zero) return IntPtr.Zero;
        return GetAncestor(h, 2); // GA_ROOT
    }
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int idx);
    // WS_EX_TOPMOST: screen-snip/capture overlays are top-most and briefly cover Claude; a
    // normal app that covers Claude is not. Used to avoid hiding the strips for such overlays.
    public static bool IsTopmost(IntPtr h) { return (GetWindowLong(h, -20) & 0x00000008) != 0; }
    // A strip can fall out of the top-most band while keeping WS_EX_TOPMOST: measured 2026-11-03,
    // the row strip sat at z 61 below Claude (z 45) and Outlook (z 54), neither top-most, so it was
    // "visible" yet drawn behind both and the user saw no buttons at all. True when a VISIBLE window
    // that is NOT top-most lies above $h and overlaps it - exactly the case the user can see.
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    // A top-most window of ANOTHER process that overlaps from above (a screen-capture overlay, say)
    // means "not now": re-topping would put the strip over it. Click-through windows (LAYERED +
    // TRANSPARENT - TRANSPARENT alone only changes painting order, the window still takes input)
    // and the panel's own windows do not count. SelfPid is settable for tests.
    public static uint SelfPid = (uint)System.Diagnostics.Process.GetCurrentProcess().Id;
    public static bool BuriedUnderNormal(IntPtr h) {
        RECT me; if (!GetWindowRect(h, out me)) return false;
        bool buried = false;
        IntPtr p = GetWindow(h, 3); // GW_HWNDPREV: the next window ABOVE
        for (int guard = 0; p != IntPtr.Zero && guard < 5000; guard++) {
            RECT o;
            if (IsWindowVisible(p) && GetWindowRect(p, out o) && o.Left < me.Right && o.Right > me.Left && o.Top < me.Bottom && o.Bottom > me.Top) {
                int ex = GetWindowLong(p, -20);
                if ((ex & 0x00000008) == 0) buried = true;
                else if ((ex & 0x00080020) != 0x00080020) { uint pid; GetWindowThreadProcessId(p, out pid); if (pid != SelfPid) return false; }
            }
            p = GetWindow(p, 3);
        }
        return buried;
    }
    // THE way anything appends a line to the log - the panel's Write-CkLog, the crash handlers
    // below, and (with the same lock and sharing, in PowerShell) the installer. Several writers
    // share one file: the UI thread, a background thread's fatal handler, Windows ending the
    // session, a CLI run, the installer. Each used to open it on its own terms, so one could hit
    // a sharing violation and silently drop the very line being written. Serialised by a
    // cross-process mutex, opened with full sharing, retried briefly. True when it was written.
    // Settable so tests contend on a lock of their own, never the live panel's.
    public static string LogMutexName = "Local\\ClaudeButtonsLog";
    // Test seam: called with the attempt number each time the file could not be opened, before
    // the retry. Null in the live panel.
    public static Action<int> LogOpenFailed;
    public static bool LogAppend(string path, string line) {
        System.Threading.Mutex m = null; bool owned = false;
        try {
            m = new System.Threading.Mutex(false, LogMutexName);
            try { owned = m.WaitOne(2000); } catch (System.Threading.AbandonedMutexException) { owned = true; }
            // No lock, no write: two unsynchronised append streams can overwrite each other's
            // bytes even with full sharing, so a line that cannot be written whole is not written.
            if (!owned) return false;
            byte[] bytes = new UTF8Encoding(false).GetBytes(line + Environment.NewLine);
            for (int attempt = 0; attempt < 5; attempt++) {
                try {
                    using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Append, System.IO.FileAccess.Write,
                                                             System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete)) {
                        fs.Write(bytes, 0, bytes.Length);
                    }
                    return true;
                } catch (System.IO.DirectoryNotFoundException) { return false; }
                catch (System.IO.IOException) {
                    var onFail = LogOpenFailed; if (onFail != null) { try { onFail(attempt); } catch { } }
                    System.Threading.Thread.Sleep(25);
                }
            }
            return false;
        } catch { return false; }
        finally {
            if (owned) { try { m.ReleaseMutex(); } catch { } }
            if (m != null) m.Dispose();
        }
    }

    // Crash log (1.11.8). The panel stopped once with nothing in its log: no exit, no error.
    // These handlers log from C#, because the moments they cover - an exception on a background
    // thread, Windows ending the session - are exactly the ones a PowerShell handler cannot be
    // trusted to run in. Installed once; re-installing re-points the path and resets the counter.
    static string crashLog;
    static bool crashLogOn;
    static bool CrashAppend(string line) {
        if (crashLog == null) return false;
        return LogAppend(crashLog, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + line);
    }
    static string OneLine(object ex) {
        string t = (ex == null) ? "(no exception object)" : ex.ToString();
        t = t.Replace("\r", " ").Replace("\n", " ");
        return t.Length > 800 ? t.Substring(0, 800) : t;
    }
    // A UI-thread exception is logged and the panel keeps going: a single failed click or paint
    // must not take every button away. But Microsoft warns the state after one is unknown, and a
    // failure that repeats (a paint that throws every frame) would otherwise flood the log for
    // ever. So: an identical message is logged once a minute at most, and UiLimit of them within
    // a minute stop the panel cleanly (StopReason, then Application.Exit -> FormClosing logs it).
    public static int UiLimit = 5;
    public static string StopReason;
    public static Action OnTooManyUiErrors = () => System.Windows.Forms.Application.Exit();
    static DateTime uiWindowStart = DateTime.MinValue;
    static int uiCount;
    static string uiLastMsg;
    static DateTime uiLastAt = DateTime.MinValue;
    static bool uiStopping;
    public static void OnUiException(Exception ex) {
        DateTime now = DateTime.Now;
        if ((now - uiWindowStart).TotalSeconds > 60) { uiWindowStart = now; uiCount = 0; }
        uiCount++;
        string msg = OneLine(ex);
        // Remembered only once it is really in the log: a write lost to a locked file must not
        // suppress the same exception's next attempt for a minute.
        if (msg != uiLastMsg || (now - uiLastAt).TotalSeconds >= 60) {
            if (CrashAppend("Unhandled UI exception (the panel kept running): " + msg)) { uiLastMsg = msg; uiLastAt = now; }
        }
        if (uiCount >= UiLimit && !uiStopping) {
            uiStopping = true;
            StopReason = uiCount + " unhandled UI exceptions within a minute - stopping, the panel's state cannot be trusted. Last: " +
                         (msg.Length > 300 ? msg.Substring(0, 300) : msg);
            CrashAppend(StopReason);
            OnTooManyUiErrors();
        }
    }
    public static void InstallCrashLog(string path) {
        crashLog = path;
        uiWindowStart = DateTime.MinValue; uiCount = 0; uiLastMsg = null; uiLastAt = DateTime.MinValue; uiStopping = false; StopReason = null;
        if (crashLogOn) return;
        crashLogOn = true;
        AppDomain.CurrentDomain.UnhandledException += (s, e) =>
            CrashAppend("FATAL unhandled exception" + (e.IsTerminating ? " - the panel is stopping" : "") + ": " + OneLine(e.ExceptionObject));
        System.Windows.Forms.Application.ThreadException += (s, e) => OnUiException(e.Exception);
        Microsoft.Win32.SystemEvents.SessionEnding += (s, e) =>
            CrashAppend("Windows session ending (" + e.Reason + ") - the panel closes with it");
    }
    // Back to the top of the top-most band, without moving, sizing or activating it.
    public static void Retop(IntPtr h) { SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);

    // Dark title bar for dialog windows (DWMWA_USE_IMMERSIVE_DARK_MODE = 20, or 19 on older Win10)
    public static void DarkTitle(IntPtr h) {
        int on = 1;
        try { if (DwmSetWindowAttribute(h, 20, ref on, 4) != 0) DwmSetWindowAttribute(h, 19, ref on, 4); } catch {}
    }
    // Dark scrollbars for a scrollable control (textbox, panel)
    [DllImport("uxtheme.dll", CharSet=CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h, string sub, string list);
    public static void DarkScroll(IntPtr h) { try { SetWindowTheme(h, "DarkMode_Explorer", null); } catch {} }

    // Per-window DPI scale (1.0 = 96 dpi). Falls back to 1.0 on older Windows.
    public static double WindowScale(IntPtr h) {
        try { uint d = GetDpiForWindow(h); if (d >= 48 && d <= 960) return d / 96.0; } catch {}
        return 0.0; // caller keeps its previous scale
    }

    public static IntPtr FindTarget(string titlePart, string procName) {
        IntPtr found = IntPtr.Zero;
        uint myPid = (uint)System.Diagnostics.Process.GetCurrentProcess().Id;
        EnumWindows((h, lp) => {
            if (!IsWindowVisible(h)) return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid == myPid) return true;
            var sb = new StringBuilder(512);
            GetWindowText(h, sb, 512);
            if (!sb.ToString().Contains(titlePart)) return true;
            if (!string.IsNullOrEmpty(procName)) {
                try {
                    string pn = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName;
                    if (!pn.Equals(procName, StringComparison.OrdinalIgnoreCase)) return true;
                } catch { return true; }
            }
            found = h; return false;
        }, IntPtr.Zero);
        return found;
    }
}
"@

# UI Automation through Windows' own COM interface (IUIAutomation), not the .NET wrapper
# (System.Windows.Automation). The wrapper leaks native memory on every query of the app's
# accessibility tree: measured 2026-12-10, 1500 rounds of the panel's own query pattern grew the
# process 71 -> 181 MB, linearly, even with a full GC each round - the panel reached 1.4 GB after a
# day here and 1.5 GB in four hours on another PC. The same 1500 rounds through this interface
# stayed flat at 66-68 MB. PowerShell only ever sees plain objects (UiaEl, UiaRect); every COM
# object that does not leave this class is released as soon as it has been read.
# The vtable order of each interface is the order in UIAutomationClient.h (Windows SDK
# 10.0.19041); a slot that is never called is a placeholder (_sNN), and the slot number is noted
# on each method that is.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace CkUiaCom {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; public POINT(int x, int y) { X = x; Y = y; } }

    [ComImport, Guid("352ffba8-0973-437c-a61f-f64cafd81df9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationCondition { }

    [ComImport, Guid("b32a92b5-bc25-4078-9c08-d7ee95c48e03"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationCacheRequest {
        void AddProperty(int propertyId);                                                             // 3
    }

    [ComImport, Guid("14314595-b4bc-4055-95f2-58f2e42c9855"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationElementArray {
        int get_Length();                                                                             // 3
        IUIAutomationElement GetElement(int index);                                                   // 4
    }

    [ComImport, Guid("a543cc6a-f4ae-494b-8239-c814481187a8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationTextRange {
        void _s03(); void _s04(); void _s05(); void _s06(); void _s07(); void _s08(); void _s09(); void _s10(); void _s11();
        [return: MarshalAs(UnmanagedType.BStr)] string GetText(int maxLength);                        // 12
    }

    [ComImport, Guid("32eba289-3583-42c9-9c59-3b6d9a1e9b6a"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationTextPattern {
        void _s03(); void _s04(); void _s05(); void _s06();
        IUIAutomationTextRange get_DocumentRange();                                                   // 7
    }

    [ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationElement {
        void SetFocus();                                                                              // 3
        void _s04();
        IUIAutomationElement FindFirst(int scope, IUIAutomationCondition condition);                 // 5
        IUIAutomationElementArray FindAll(int scope, IUIAutomationCondition condition);              // 6
        void _s07();
        IUIAutomationElementArray FindAllBuildCache(int scope, IUIAutomationCondition condition,
                                                    IUIAutomationCacheRequest cacheRequest);         // 8
        void _s09(); void _s10(); void _s11(); void _s12(); void _s13(); void _s14(); void _s15();
        [return: MarshalAs(UnmanagedType.IUnknown)] object GetCurrentPattern(int patternId);         // 16
        void _s17(); void _s18(); void _s19();
        int get_CurrentProcessId();                                                                   // 20
        int get_CurrentControlType();                                                                 // 21
        void _s22(); void _s23(); void _s24(); void _s25(); void _s26(); void _s27(); void _s28();
        void _s29(); void _s30(); void _s31(); void _s32(); void _s33(); void _s34(); void _s35();
        void _s36(); void _s37(); void _s38(); void _s39(); void _s40(); void _s41(); void _s42();
        RECT get_CurrentBoundingRectangle();                                                          // 43
        void _s44(); void _s45(); void _s46(); void _s47(); void _s48(); void _s49(); void _s50();
        void _s51(); void _s52(); void _s53(); void _s54();
        [return: MarshalAs(UnmanagedType.BStr)] string get_CachedName();                              // 55
        void _s56(); void _s57(); void _s58(); void _s59(); void _s60(); void _s61(); void _s62();
        void _s63(); void _s64(); void _s65(); void _s66(); void _s67(); void _s68(); void _s69();
        void _s70(); void _s71(); void _s72(); void _s73(); void _s74();
        RECT get_CachedBoundingRectangle();                                                           // 75
    }

    [ComImport, Guid("4042c624-389c-4afc-a630-9df854a541fc"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomationTreeWalker {
        IUIAutomationElement GetParentElement(IUIAutomationElement element);                         // 3
    }

    [ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IUIAutomation {
        int CompareElements(IUIAutomationElement el1, IUIAutomationElement el2);                     // 3
        void _s04(); void _s05();
        IUIAutomationElement ElementFromHandle(IntPtr hwnd);                                          // 6
        IUIAutomationElement ElementFromPoint(POINT pt);                                              // 7
        IUIAutomationElement GetFocusedElement();                                                     // 8
        void _s09(); void _s10(); void _s11(); void _s12(); void _s13(); void _s14(); void _s15();
        IUIAutomationTreeWalker get_RawViewWalker();                                                  // 16
        void _s17(); void _s18(); void _s19();
        IUIAutomationCacheRequest CreateCacheRequest();                                               // 20
        void _s21(); void _s22();
        IUIAutomationCondition CreatePropertyCondition(int propertyId,
                                                       [MarshalAs(UnmanagedType.Struct)] object value); // 23
    }

    [ComImport, Guid("ff48dba4-60ef-4201-aa87-54103eef594e")] public class CUIAutomation { }
}

// A rectangle in physical screen pixels, with the property names the panel already used on
// System.Windows.Rect, so the geometry code reads the same.
public sealed class UiaRect {
    public double X { get; private set; }
    public double Y { get; private set; }
    public double Width { get; private set; }
    public double Height { get; private set; }
    internal UiaRect(CkUiaCom.RECT r) { X = r.Left; Y = r.Top; Width = r.Right - r.Left; Height = r.Bottom - r.Top; }
}

// One element. Name/Rect are what was read when it was found (cached for FindCached, live for
// FindByName); the methods read the element again, now.
public sealed class UiaEl {
    internal readonly CkUiaCom.IUIAutomationElement E;
    public string Name { get; internal set; }
    public UiaRect Rect { get; internal set; }
    public string ControlType { get; internal set; }   // "ControlType.Edit", as the panel's config checks expect
    internal UiaEl(CkUiaCom.IUIAutomationElement e) { E = e; }
    public UiaRect CurrentRect() { return new UiaRect(E.get_CurrentBoundingRectangle()); }
    public int CurrentProcessId() { return E.get_CurrentProcessId(); }
    public void SetFocus() { E.SetFocus(); }
    // The parent in the raw view, or null at the top.
    public UiaEl Parent() { var p = CkUia.Walker.GetParentElement(E); return p == null ? null : new UiaEl(p); }
    // The element's text through its TextPattern, or null when it has none. Null means unknown,
    // never empty.
    public string ReadText() {
        object o = null; CkUiaCom.IUIAutomationTextRange r = null;
        try {
            o = E.GetCurrentPattern(CkUia.TextPatternId);
            var tp = o as CkUiaCom.IUIAutomationTextPattern;
            if (tp == null) return null;
            r = tp.get_DocumentRange();
            return r == null ? null : r.GetText(-1);
        } finally { CkUia.Release(r); CkUia.Release(o); }
    }
    // The first descendant that offers a TextPattern, or null.
    public UiaEl FindFirstText() {
        var c = CkUia.A.CreatePropertyCondition(CkUia.IsTextPatternAvailableProp, true);
        try { var f = E.FindFirst(CkUia.Descendants, c); return f == null ? null : new UiaEl(f); }
        finally { CkUia.Release(c); }
    }
}

public static class CkUia {
    internal const int Descendants = 4;
    internal const int TextPatternId = 10014;
    internal const int RectProp = 30001, ControlTypeProp = 30003, NameProp = 30005, IsTextPatternAvailableProp = 30040;
    public const int Button = 50000, Edit = 50004, Group = 50026;
    static CkUiaCom.IUIAutomation a;
    static CkUiaCom.IUIAutomationTreeWalker walker;
    internal static CkUiaCom.IUIAutomation A { get { if (a == null) a = (CkUiaCom.IUIAutomation)new CkUiaCom.CUIAutomation(); return a; } }
    internal static CkUiaCom.IUIAutomationTreeWalker Walker { get { if (walker == null) walker = A.get_RawViewWalker(); return walker; } }
    internal static void Release(object o) { if (o != null && Marshal.IsComObject(o)) { try { Marshal.ReleaseComObject(o); } catch { } } }

    public static UiaEl FromHandle(IntPtr hwnd) { var e = A.ElementFromHandle(hwnd); return e == null ? null : new UiaEl(e); }
    public static UiaEl FromPoint(int x, int y) { var e = A.ElementFromPoint(new CkUiaCom.POINT(x, y)); return e == null ? null : new UiaEl(e); }
    public static UiaEl Focused() { var e = A.GetFocusedElement(); return e == null ? null : new UiaEl(e); }
    public static bool Same(UiaEl x, UiaEl y) { return x != null && y != null && A.CompareElements(x.E, y.E) != 0; }
    // Ask for a window's accessibility root and let it go at once: what turns Chromium's web
    // accessibility tree on.
    public static void Touch(IntPtr hwnd) { Release(A.ElementFromHandle(hwnd)); }

    // An element can go away between the walk that found it and the read of its properties,
    // which happens while Claude renders (a reply streaming in): the read then fails with
    // UIA_E_ELEMENTNOTAVAILABLE. Measured live, 3 to 16 passes in 1000, each of which cost the
    // panel its panes. .NET's wrapper left such an element out; so do FindByName and
    // FindCached, and count it here.
    public static int SkippedElements;
    public static int InjectReadFailures;   // tests: fail this many element reads as if gone
    internal static void ReadGuard() {
        if (InjectReadFailures > 0) { InjectReadFailures--; throw new COMException("injected", unchecked((int)0x80040201)); }
    }

    // Every descendant with this exact Name, with its control type and rectangle read now. An
    // element that disappears while being read is left out.
    public static UiaEl[] FindByName(UiaEl root, string name) {
        var list = new List<UiaEl>();
        CkUiaCom.IUIAutomationCondition c = null; CkUiaCom.IUIAutomationElementArray arr = null;
        try {
            c = A.CreatePropertyCondition(NameProp, name);
            arr = root.E.FindAll(Descendants, c);
            int n = arr == null ? 0 : arr.get_Length();
            for (int i = 0; i < n; i++) {
                CkUiaCom.IUIAutomationElement e = null;
                try {
                    e = arr.GetElement(i);
                    ReadGuard();
                    var el = new UiaEl(e) { Name = name };
                    el.ControlType = ControlTypeName(e.get_CurrentControlType());
                    el.Rect = new UiaRect(e.get_CurrentBoundingRectangle());
                    list.Add(el);
                } catch (COMException) { Release(e); SkippedElements++; }
            }
        } finally { Release(arr); Release(c); }
        return list.ToArray();
    }

    // Every descendant of one control type, with Name and rectangle fetched in the same
    // cross-process batch (a cache request) instead of one round-trip each.
    public static UiaEl[] FindCached(UiaEl root, int controlTypeId) {
        var list = new List<UiaEl>();
        CkUiaCom.IUIAutomationCacheRequest cr = null; CkUiaCom.IUIAutomationCondition c = null; CkUiaCom.IUIAutomationElementArray arr = null;
        try {
            cr = A.CreateCacheRequest(); cr.AddProperty(NameProp); cr.AddProperty(RectProp);
            c = A.CreatePropertyCondition(ControlTypeProp, controlTypeId);
            arr = root.E.FindAllBuildCache(Descendants, c, cr);
            int n = arr == null ? 0 : arr.get_Length();
            string type = ControlTypeName(controlTypeId);
            for (int i = 0; i < n; i++) {
                CkUiaCom.IUIAutomationElement e = null;
                try {
                    e = arr.GetElement(i);
                    ReadGuard();
                    list.Add(new UiaEl(e) { Name = e.get_CachedName(), Rect = new UiaRect(e.get_CachedBoundingRectangle()), ControlType = type });
                } catch (COMException) { Release(e); SkippedElements++; }
            }
        } finally { Release(arr); Release(c); Release(cr); }
        return list.ToArray();
    }

    // UIA_*ControlTypeId (UIAutomationClient.h) -> the programmatic names the panel's
    // uiaComposerType setting is written in.
    static readonly string[] types = {
        "Button", "Calendar", "CheckBox", "ComboBox", "Edit", "Hyperlink", "Image", "ListItem", "List", "Menu",
        "MenuBar", "MenuItem", "ProgressBar", "RadioButton", "ScrollBar", "Slider", "Spinner", "StatusBar", "Tab", "TabItem",
        "Text", "ToolBar", "ToolTip", "Tree", "TreeItem", "Custom", "Group", "Thumb", "DataGrid", "DataItem",
        "Document", "SplitButton", "Window", "Pane", "Header", "HeaderItem", "Table", "TitleBar", "Separator", "SemanticZoom",
        "AppBar" };
    public static string ControlTypeName(int id) {
        int i = id - 50000;
        return (i >= 0 && i < types.Length) ? "ControlType." + types[i] : "ControlType." + id;
    }
}
'@

# WinEvent hooks: let Windows tell us when the Claude window is moved/resized, shown/
# hidden, or (de)foregrounded, instead of polling those every tick. The callback only
# flips a Dirty flag; the timer consumes it to run the expensive window/UIA/reposition
# work on demand (with a slow backstop, so a missed event just means a slightly-late
# reposition rather than a stall). The delegate is held in a C# STATIC field on purpose:
# a PowerShell-side delegate would be GC-collected while Windows still holds the native
# pointer and crash the process on the next event - the classic PS 5.1 callback footgun.
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WinHook {
    delegate void WinEventDelegate(IntPtr hHook, uint ev, IntPtr hwnd, int idObj, int idChild, uint thread, uint time);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr hmod, WinEventDelegate cb, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
    // SHOW..NAMECHANGE spans show/hide/reorder/focus/location/name - i.e. Claude being
    // moved, resized, shown/hidden, or switching the displayed chat (its title changes).
    const uint EVENT_OBJECT_SHOW = 0x8002, EVENT_OBJECT_NAMECHANGE = 0x800C;
    const uint OUTOFCONTEXT = 0x0000, SKIPOWNPROCESS = 0x0002;
    static WinEventDelegate _cb;   // rooted here so the GC never frees the native callback
    static IntPtr _hFg, _hObj;
    // volatile: the callback runs on our message-loop thread, but a plain field could be
    // cached; volatile guarantees the timer sees the latest value.
    static volatile bool _dirty = true;   // start dirty so the first tick positions
    public static uint TargetPid = 0;     // set by the panel so LOCATIONCHANGE noise from
                                          // other apps is ignored (Claude has multiple procs,
                                          // so 0 = accept all until the panel narrows it).
    static void OnEvent(IntPtr hHook, uint ev, IntPtr hwnd, int idObj, int idChild, uint thread, uint time) {
        // Foreground changes always matter (Claude gaining/losing focus). Object events
        // (move/resize/show/hide) fire constantly across the desktop, so when we know
        // Claude's PID, ignore object events from other processes.
        if (ev != EVENT_SYSTEM_FOREGROUND && TargetPid != 0) {
            uint pid; GetWindowThreadProcessId(hwnd, out pid);
            if (pid != TargetPid) return;
        }
        _dirty = true;
    }
    public static void Start() {
        _cb = OnEvent;
        _hFg = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, IntPtr.Zero, _cb, 0, 0, OUTOFCONTEXT | SKIPOWNPROCESS);
        _hObj = SetWinEventHook(EVENT_OBJECT_SHOW, EVENT_OBJECT_NAMECHANGE, IntPtr.Zero, _cb, 0, 0, OUTOFCONTEXT | SKIPOWNPROCESS);
    }
    public static void Stop() {
        try { if (_hFg != IntPtr.Zero) UnhookWinEvent(_hFg); if (_hObj != IntPtr.Zero) UnhookWinEvent(_hObj); } catch {}
    }
    // Returns true (and clears) if an event arrived since the last call.
    public static bool Consume() { bool d = _dirty; _dirty = false; return d; }
    public static void Touch() { _dirty = true; }   // force the next tick to do full work
}
"@

# Enumerate a window's Chrome_RenderWidgetHostHWND children. Requesting the accessibility
# root of each is what turns ON Chromium's web AXTree (it stays off until an AT client asks),
# which is the only way to see the chat panes/composers of the Electron app from outside.
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class CkChild {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr h, EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet=CharSet.Auto)] static extern int GetClassName(IntPtr h, StringBuilder s, int m);
    public static IntPtr[] RenderWidgets(IntPtr top) {
        var list = new List<IntPtr>();
        EnumChildWindows(top, (h, l) => {
            var sb = new StringBuilder(200); GetClassName(h, sb, 200);
            if (sb.ToString().StartsWith("Chrome_RenderWidgetHostHWND")) list.Add(h);
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }
}
"@

[CkDpi]::Enable()
# Startup scale from the primary monitor; updated per-window once the target is found.
$g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
$script:scale = $g.DpiX / 96.0
$g.Dispose()
$script:winScale = $script:scale   # scale of the monitor the Claude window is on
function S([double]$v) { [int][Math]::Round($v * $script:scale) }        # control sizing (startup scale)
function SW([double]$v) { [int][Math]::Round($v * $script:winScale) }    # positioning vs the target window

# ---------- Logging ----------
$script:logPath = Join-Path $env:LOCALAPPDATA 'claude-buttons.log'
# A running panel keeps this file; a clean exit deletes it. Finding it at start therefore means
# the previous panel was killed, crashed hard or lost power - the cases nothing can log as they
# happen (Test-PreviousRun). The panel rewrites it once a minute with its own last sign of life
# (Write-RunMarker), so that time is always the panel's own - never a line some other process
# (a duplicate launch, the CLI, the installer) appended to the shared log after it.
$script:runMarker = Join-Path $env:LOCALAPPDATA 'claude-buttons.running'
$script:runStarted = Get-Date
$script:runMarkerAt = Get-Date '2000-01-01'
$script:exitReason = $null
$script:lastLogMsg = ''
$script:lastLogAt = Get-Date '2000-01-01'
# -PassThru returns $true only when the line actually reached the file. It is opt-in because a
# PowerShell function's return value goes to the pipeline: the hundreds of existing callers use
# Write-CkLog as a statement, and a bare $true from every one of them would leak into the return
# value of whatever function they sit in. A failed write (LogAppend returning false) is thrown,
# so the catch sees it and the dedupe state is left untouched.
function Write-CkLog([string]$msg, [switch]$PassThru) {
    try {
        if ($script:lastLogMsg -eq $msg -and ((Get-Date) - $script:lastLogAt).TotalSeconds -lt 60) {
            if ($PassThru) { return $false }
            return
        }
        # Through CkWin.LogAppend, the one writer every process and thread shares (see there).
        if (-not [CkWin]::LogAppend($script:logPath, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg")) { throw 'log write failed' }
        $script:lastLogMsg = $msg; $script:lastLogAt = Get-Date
        if ($PassThru) { return $true }
    } catch { if ($PassThru) { return $false } }
}

# The run marker's one line: who this panel is and when it was last alive.
function Format-RunMarker([int]$procId, [string]$version, [datetime]$started, [datetime]$alive) {
    return ("pid {0}, v{1}, started {2}, alive {3}" -f $procId, $version, $started.ToString('yyyy-MM-dd HH:mm:ss'), $alive.ToString('yyyy-MM-dd HH:mm:ss'))
}
# Written to a sibling file and swapped in, so a panel killed mid-write leaves the previous,
# complete marker - not an empty one that no longer names it (the installer could then not
# recognise a panel it stopped, and the next start would report an unexplained stop).
function Write-RunMarker {
    $tmp = "$($script:runMarker).tmp"
    try {
        [IO.File]::WriteAllText($tmp, (Format-RunMarker $PID $CB_VERSION $script:runStarted (Get-Date)), (New-Object System.Text.UTF8Encoding $false))
        # [NullString]::Value, not $null: PowerShell passes $null to a .NET string as "", which
        # File.Replace rejects as a backup path - every heartbeat would fail and keep the old marker.
        if ([IO.File]::Exists($script:runMarker)) { [IO.File]::Replace($tmp, $script:runMarker, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $script:runMarker) }
    } catch { try { [IO.File]::Delete($tmp) } catch {} }
    $script:runMarkerAt = Get-Date
}
# The log line for a previous panel that did not close cleanly, or $null when it did (no marker).
function Test-PreviousRun([string]$marker) {
    if (-not (Test-Path -LiteralPath $marker)) { return $null }
    $txt = try { ([string](Get-Content -LiteralPath $marker -Raw -ErrorAction Stop)).Trim() } catch { '' }
    $who = if ($txt -match '^(pid \d+, v[^,]+, started [\d\- :]+)') { $Matches[1] } else { 'unknown' }
    $at = if ($txt -match 'alive (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') { $Matches[1] } else { 'unknown' }
    return "The previous panel ($who) stopped without closing - killed, crashed hard or the PC lost power. It was last alive at $at"
}

# ---------- Config ----------
$configPath = Join-Path $PSScriptRoot 'buttons.json'
$activePath = Join-Path $env:USERPROFILE '.claude\active-session.json'

# Marker file so the /pin and /unpin skills know where this install keeps buttons.json,
# without hardcoding any username or path. Written ONLY by a real panel launch: any invocation
# that runs from a temp/dev copy must never repoint a live install's marker. That includes
# -SmokeTest and the -AddButton/-RemoveButton CLI, which the skills themselves call - a CLI
# run from the wrong folder would rewrite the very file the skills use to find the panel, and
# the breakage is self-propagating because there is then no correct path left to recover from.
# No BOM: the skills read this as a PATH, and a leading U+FEFF is a silent "file not found".
# Deliberately a FUNCTION, called only after the single-instance mutex is won (see the bottom
# of this file). Writing it here would still repoint a live install's marker when someone
# double-clicks a repo copy once: that duplicate exits at the single-instance guard ~2000 lines
# later, but by then it has already rewritten the file the skills use to find the panel.
function Write-InstallMarker {
    if ($SmokeTest -or $AddButton -or $RemoveButton) { return }
    try {
        $markerDir = Join-Path $env:USERPROFILE '.claude'
        if (Test-Path $markerDir) {
            [IO.File]::WriteAllText((Join-Path $markerDir 'claude-buttons-path.txt'), $configPath,
                                    (New-Object System.Text.UTF8Encoding($false)))
        }
    } catch {}
}

# Cross-process lock so panel writes and /pin edits never clobber each other.
#
# The name is overridable ONLY so the test suite can run without touching the live panel's lock.
# Hardcoded, the suite's concurrent-writer test took this exact mutex and held it ~1.2s per run;
# Update-Config waits 2000ms and then DROPS the user's edit with nothing but a log line, so
# running the tests on a machine with the panel open could silently discard a pin, a colour
# choice or a group dissolve. Two suite runs also collided with each other, and the loser exited
# non-zero without printing a FAIL line - which manufactures false CAUGHT verdicts in mutation
# testing. Child powershell.exe CLI invocations inherit this variable; Start-Job does NOT, so a
# job-based holder must be passed the name explicitly (see tests/panel.tests.ps1).
$script:cfgLockName = if ($env:CB_CONFIG_LOCK) { $env:CB_CONFIG_LOCK } else { 'Local\ClaudeButtonsConfig' }
$script:cfgLock = New-Object System.Threading.Mutex($false, $script:cfgLockName)

# The exact text the current in-memory config was PARSED FROM. Write-ConfigAtomic compares the
# file against this before replacing it, which is how a hand edit made during a panel change
# stops being silently erased (see the comment there).
#
# It is set by the READ and never by a write, and that is the whole point. The obvious version
# of this check - "has buttons.json changed since the panel last touched it" - is anchored on
# the wrong event: the panel writes this file on every pin, rename, move and colour change, so
# such a check either compares against the panel's own output (and never fires) or fires on
# every single edit the panel makes. Anchoring on the read means the question asked is the one
# that matters: is the file still what this pending change was computed from?
$script:cfgReadRaw = $null
# Set when a write was REFUSED because the file moved underneath it, so the caller can tell the
# user instead of returning $false into silence. Reset by Notify-ConfigClobber.
$script:cfgClobber = $false

function Read-FreshConfig {
    $lastErr = ''
    for ($i = 0; $i -lt 3; $i++) {
        try {
            # Keep the raw text, and keep it from the SAME call that was parsed - re-reading the
            # file to get a token would leave a window in which the two disagree, which is the
            # very race this exists to close.
            $raw = Get-Content $configPath -Raw -Encoding UTF8
            $c = $raw | ConvertFrom-Json
            # Normalize: a valid JSON file missing the buttons array must not crash callers
            if ($null -eq $c.buttons) { $c | Add-Member -NotePropertyName buttons -NotePropertyValue @() -Force }
            $script:cfgReadRaw = $raw
            return $c
        }
        catch { $lastErr = [string]$_.Exception.Message; Start-Sleep -Milliseconds 120 }
    }
    # No successful read means no baseline. Leaving a stale one here would let the NEXT write
    # validate against a file version nobody read.
    $script:cfgReadRaw = $null
    # Name the one unreadable-config cause a user can create by hand and could never diagnose
    # from a generic message: PS 5.1's ConvertFrom-Json THROWS on an object carrying two keys
    # that differ only in case ("Deploy" and "deploy"). The panel then falls back to defaults,
    # which reads on screen as a spontaneous reset - buttons apparently gone, with nothing said.
    # This is also the reason group names are matched case-INSENSITIVELY (see Resolve-GroupName):
    # the panel must never be able to WRITE a file it cannot read back.
    if ($lastErr -match 'duplicated keys') {
        Write-CkLog ("buttons.json contains two keys that differ only in CASE, which PowerShell 5.1 cannot parse. " +
                     "The panel is running on DEFAULTS - your buttons are still in the file and it has not been " +
                     "changed, but the duplicate must be renamed by hand before they come back. Details: $lastErr")
    } else {
        Write-CkLog ("Could not read buttons.json (locked/invalid after 3 attempts)" + $(if ($lastErr) { ": $lastErr" } else { '' }))
    }
    return $null
}

# $expectRaw is the text the caller's change was computed from - $script:cfgReadRaw as captured
# right after ITS OWN Read-FreshConfig. Pass $null only when there is genuinely no baseline.
function Write-ConfigAtomic($cfg, $expectRaw) {
    for ($i = 0; $i -lt 3; $i++) {
        try {
            # LOST-UPDATE GUARD. The config mutex only binds writers that take it. A user editing
            # buttons.json in Notepad, or any tool that is not this panel, takes nothing - and
            # this function replaces the WHOLE file, so their save was erased by whatever the
            # panel happened to be doing. Read-FreshConfig inside the lock narrows the window to
            # the duration of one transform, but a transform is not instant and nothing detected
            # the overlap.
            #
            # Checked INSIDE the retry loop, not once above it: attempts 2 and 3 happen 150ms
            # apart after an IO failure, and an external save landing in that gap would sail
            # straight through a check that only ran before the first attempt.
            #
            # -cne, not -ne: -ne is case-insensitive, so a hand edit that only changed a label
            # from "deploy" to "Deploy" would compare equal and be overwritten. Same reasoning as
            # Same-Button.
            #
            # A file that cannot be read right now ($cur -eq $null) is NOT treated as a conflict:
            # it is almost always a momentary share violation, and refusing there would turn a
            # transient lock into a lost user edit - the failure this is meant to prevent.
            if ($null -ne $expectRaw) {
                $cur = $null
                try { $cur = Get-Content $configPath -Raw -Encoding UTF8 } catch { $cur = $null }
                if ($null -ne $cur -and $cur -cne $expectRaw) {
                    $script:cfgClobber = $true
                    Write-CkLog ('buttons.json was changed by something else after the panel read it - ' +
                                 'refusing to overwrite. The panel-side change was NOT saved; the file on disk is intact.')
                    return $false
                }
            }
            $tmp = "$configPath." + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp'
            # Depth 100, not 6: PS 5.1 does not error past -Depth, it stringifies the over-deep
            # node into "@{k=v}", silently and irreversibly corrupting anything nested that a
            # newer version or a hand-editing user put there. No BOM: buttons.json is JSON, and
            # the marker/skill readers are strict (Set-Content -Encoding UTF8 emits a BOM here).
            $json = $cfg | ConvertTo-Json -Depth 100
            [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
            Move-Item -Path $tmp -Destination $configPath -Force
            $script:cfgTime = (Get-Item $configPath).LastWriteTimeUtc
            return $true
        } catch { Start-Sleep -Milliseconds 150 }
    }
    Write-CkLog 'Could not write buttons.json (3 attempts)'
    return $false
}

$script:config = Read-FreshConfig
if (-not $script:config) {
    # H3: a corrupt/locked buttons.json must not kill the panel (launched hidden, the
    # user would just see nothing). Fall back to the shipped defaults, else an empty
    # in-memory config, log it, and carry on. The bad file is left untouched on disk.
    Write-CkLog 'buttons.json unreadable at startup - falling back to defaults (file left untouched)'
    $defPath = Join-Path $PSScriptRoot 'buttons.default.json'
    try { $script:config = Get-Content $defPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $script:config = $null }
    if (-not $script:config) {
        $script:config = [pscustomobject]@{ schemaVersion = 1; buttons = @() }
    }
    if ($null -eq $script:config.buttons) { $script:config | Add-Member -NotePropertyName buttons -NotePropertyValue @() -Force }
    # If this was a transient lock, keep retrying the real file (unchanged mtime) for a short
    # window so it self-heals; after that, stop hammering (a permanently bad file would otherwise
    # burn ~360ms on every 200ms tick). A later real edit changes the mtime and reloads normally.
    $script:cfgHealUntil = (Get-Date).AddSeconds(5)
}
try { $script:cfgTime = (Get-Item $configPath).LastWriteTimeUtc } catch { $script:cfgTime = Get-Date '2000-01-01' }
$script:activeSession = ''
$script:activeTime = $null
$script:activeTs = $null        # timestamp from the hook (UTC)
$script:activeExpired = $false  # signal older than 10 min -> hide chat buttons

$targetTitle = 'Claude'
if ($script:config.targetTitle) { $targetTitle = [string]$script:config.targetTitle }
$targetProcess = 'claude'
if ($null -ne $script:config.targetProcess) { $targetProcess = [string]$script:config.targetProcess }

# App-dependent names/measures - editable in buttons.json without code changes if the app updates
$script:uiaPaneName = 'Primary pane'    # accessibility name of the (first) chat area
if ($script:config.uiaPaneName) { $script:uiaPaneName = [string]$script:config.uiaPaneName }
# Matches EVERY chat pane in split/grid view: "Primary pane", "Secondary pane", "Tertiary pane"...
$script:uiaPaneMatch = ' pane$'
if ($script:config.uiaPaneMatch) { $script:uiaPaneMatch = [string]$script:config.uiaPaneMatch }
# Accessible name of the chat composer. Overridable like every other app-dependent name, so a
# rename or localization on Claude's side can be self-healed from buttons.json.
# (Applied by Set-ComposerConfig below, at startup AND on every config reload.)
# Control types the composer may be exposed as. The app shipped it as a Group until October 2026,
# then as an Edit - same accessible name, different role. A hardcoded Group matched nothing, so
# Get-Composers returned 0, every strip hid itself, and the only symptom was the log repeating
# "measured=0" (66705 times on this machine before anyone noticed). The type is therefore a knob
# like the name - uiaComposerType in buttons.json, a comma-separated list - so the next such
# change can be self-healed from the config rather than waiting for a release. '*' accepts any
# type and relies on the name plus the geometry filter alone: the escape hatch if the app moves to
# a third role. Missing, blank, or a list that parses to nothing (", ,") falls back to the default
# - never to "any", which a typo should not be able to switch on.
function ConvertTo-ComposerTypes([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return @('Group', 'Edit') }
    if ($raw.Trim() -eq '*') { return @() }
    $list = @($raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($list.Count -eq 0) { return @('Group', 'Edit') }
    return $list
}
# Empty $allowed means "any type". The comparison is case-insensitive on purpose: a config that
# says "edit" means Edit. ProgrammaticName is "ControlType.Edit", so strip the prefix first.
function Test-ComposerTypeAllowed([string]$programmaticName, $allowed) {
    $set = @($allowed)
    if ($set.Count -eq 0) { return $true }
    $t = $programmaticName -replace '^ControlType\.', ''
    return ($set -contains $t)
}
# Derives the composer lookup from the config. Called at startup and again whenever buttons.json
# is reloaded: both knobs exist so a broken dock can be self-healed by editing the file, and the
# log line in Get-Composers tells the user to do exactly that - a value read only at startup
# would make that advice a lie until the panel was restarted. Returns $true when anything changed,
# so the caller can re-arm the warning and force a fresh UIA pass instead of waiting out the
# stability backoff.
function Set-ComposerConfig($cfg) {
    $name = 'Prompt'
    if ($cfg -and $cfg.uiaComposerName) { $name = [string]$cfg.uiaComposerName }
    $rawType = ''
    if ($cfg -and $cfg.uiaComposerType) { $rawType = [string]$cfg.uiaComposerType }
    $types = @(ConvertTo-ComposerTypes $rawType)
    $changed = ($name -cne [string]$script:uiaComposerName) -or
               ((@($types) -join ',') -cne (@($script:uiaComposerTypes) -join ',')) -or
               ($null -eq $script:uiaComposerTypes)
    $script:uiaComposerName = $name
    $script:uiaComposerTypes = $types
    return [bool]$changed
}
$script:uiaComposerName = $null; $script:uiaComposerTypes = $null
[void](Set-ComposerConfig $script:config)
# Side-strip button size, in logical px, scaled for the monitor like everything else.
# The control row is 27 to match the app's own bottom-bar buttons. The side strips sat at the
# same 27, which reads as too big beside the app's smaller in-chat icons (measured: mostly 20x20,
# some 21x21 and 25x24). This is a matter of taste rather than correctness, so it is a knob.
# PIXELS, applied as-is on every monitor - see the sizing pass for why this one is not scaled.
# 21 is what the panel's owner approved on screen. They named "14", but that was read through
# S() on a 150% monitor and drew 21 physical pixels; taking the 14 literally would have shrunk
# the bar on the very screen they had just accepted. The number that matters is the one that
# was looked at, not the one that was typed.
# How far OUTWARD a side bar sits from the chat, in logical px. Positive moves it away from the
# chat on both sides. Exists because the chat's visual container edge is not in the accessibility
# tree - see the placement code - so the anchor is always somewhere inside the rounded box and
# the last few pixels are a judgement the panel cannot make for itself.
$script:sideNudge = 0
if ($null -ne $script:config.sideNudge) {
    $v = [int]$script:config.sideNudge
    if ($v -ge -40 -and $v -le 200) { $script:sideNudge = $v }
}
# Vertical companion to sideNudge. The side bars align their lowest button to the app's control
# row, measured off the control itself - but the app's own padding is not in the tree either, so
# the last few pixels are the same unmeasurable judgement as the horizontal case. Negative lifts.
$script:sideNudgeY = 0
if ($null -ne $script:config.sideNudgeY) {
    $v = [int]$script:config.sideNudgeY
    if ($v -ge -100 -and $v -le 100) { $script:sideNudgeY = $v }
}
$script:btnLogical = 21
if ($script:config.btnSize) {
    $v = [int]$script:config.btnSize
    # Clamp: below 10 the glyph is unreadable. The top was 40, but a side bar is sized in raw
    # screen pixels (see the sizing pass), so on a 150% monitor 32 drew no bigger than 21 of the
    # app's own units beside its 51 px buttons - "tiny even at the largest size". 64 covers that
    # with room to spare; a bar too wide for its margin still hides rather than overlap the chat.
    if ($v -ge 10 -and $v -le 64) { $script:btnLogical = $v }
}
# Side bars are a fixed number of SCREEN pixels by default (see the sizing pass): the same size on
# every monitor. sideFollowScale makes them follow the monitor's scaling instead, like the app's
# own buttons do - 32 at 150% draws 48 px - for whoever would rather match the app than the screen.
$script:sideFollowScale = ($script:config.sideFollowScale -eq $true)
# The side buttons' size in screen pixels, under whichever of those two rules is chosen.
function Get-SideBtnPx { if ($script:sideFollowScale) { return [int](S $script:btnLogical) }; return [int]$script:btnLogical }
$script:uiaSidebarName = 'Sidebar'      # accessibility name of the sidebar (fallback strategy)
if ($script:config.uiaSidebarName) { $script:uiaSidebarName = [string]$script:config.uiaSidebarName }
$script:zoneTop = 45                    # height (logical px) of the top zone holding the chat-title tab
if ($script:config.zoneTop) { $script:zoneTop = [int]$script:config.zoneTop }
$script:zoneBottom = 55                 # height of the bottom zone holding the app's own buttons
if ($script:config.zoneBottom) { $script:zoneBottom = [int]$script:config.zoneBottom }
$script:fallbackRow = 33                # fallback: strip center above the window bottom
if ($script:config.fallbackRow) { $script:fallbackRow = [int]$script:config.fallbackRow }
$script:stripGap = 10                   # gap between the app's buttons and the strip
if ($script:config.stripGap) { $script:stripGap = [int]$script:config.stripGap }
$script:reservedW = 380                 # width reserved for the app's own bar elements (compact threshold)
if ($script:config.reservedW) { $script:reservedW = [int]$script:config.reservedW }
$script:relX = 0.0
if ($null -ne $script:config.relX) { $script:relX = [double]$script:config.relX }
$script:vNudge = [int]$script:config.vNudge   # vertical nudge in px (+ = down, - = up); 0 if unset
$script:tipCtrl = $null    # control the hover tip is currently showing for
$script:tipsOff = [bool]$script:config.tipsOff   # hover-tooltip off switch (grip menu; persisted)
$script:kebabBar = 'row'                         # which bar the kebab itself lives on
if ($script:config.kebabBar) { $script:kebabBar = [string]$script:config.kebabBar }

# ---------- Language (default: English; switch in the grip menu) ----------
$script:lang = 'en'
if ($script:config.lang) { $script:lang = [string]$script:config.lang }
$script:strings = @{
    en = @{
        rename = 'Rename...'; moveLeft = 'Move left'; moveRight = 'Move right'; remove = 'Remove this button'
        pinNew = 'Pin new button'; custom = 'Other: type your own...'; onlyChat = 'Only this chat'; globalScope = 'Global (all chats)'
        closePanel = 'Close panel'; language = 'Language'
        confirm = 'Confirm?'; gripTip = 'Click: menu'
        dupPin = 'That command is already pinned in this scope.'
        tipGlobal = 'Global'; tipChatOnly = 'Only in this chat'; tipChatIn = 'Only in chat: {0}'
        tipSends = 'types and sends'; tipInserts = 'inserts text only'; tipRemove = 'Right-click: rename / move / remove'
        tipGroup = 'Group of {0}'; tipGroupHint = 'Hover to open - right-click: rename / set icon'
        tipShift = 'Shift-click: insert without sending'
        sendBlank = 'Not sent: this button has no text to send. Check its text in buttons.json.'
        sendNoClipboard = 'Not sent: the clipboard was unavailable, so nothing was pasted. The message box was not changed.'
        sendMismatch = 'Not sent: the paste did not land as expected. Check the message box before sending - something else may be in it.'
        sendUnverified = 'Not sent: could not read the message box to confirm the paste. Nothing was submitted.'
        sendNoPane = 'Not sent: the panel could not tell which chat this button belongs to, so it did not risk sending to the wrong one. Click the chat, then try again.'
        sendFocusLost = 'Not submitted: the text was inserted correctly, but the cursor left the message box before it could be sent. The text is ready - press Enter to send it.'
        clipHeld = 'Your clipboard is still on hold. The paste was never confirmed, so the button text has to stay on the clipboard until Claude reads it - putting your own contents back now could paste them into the chat. Copy anything at all to take your clipboard back.'
        clipBack = 'Your clipboard has been given back: the paste finally landed, so the contents from before the click are restored.'
        clipDropped = 'Your clipboard was NOT restored: you copied something else while it was on hold, and overwriting that would have lost it. The older contents are gone.'
        sendLeaseOpen = 'Not sent: the previous click is still holding your clipboard, and a second send now would discard the backup of it. Wait for the first one to finish, or copy anything to release it.'
        noActive = 'The panel cannot tell which chat is active right now (send a message in the chat first). The button was NOT pinned.'
        removeAmbiguous = 'Not removed: two or more buttons have exactly the same name, text and scope, so the panel cannot tell which one you clicked. Rename or retype one of them first. Nothing was changed.'
        cfgClobber = 'Not saved: buttons.json was changed by something else while this edit was being made, so the panel did not overwrite it. The change you just made was dropped - the file was not. The panel has reloaded; try again.'
        pinTitle = 'Pin new button'; askText = 'Text/command the button should type (e.g. /my-command or plain text):'
        askLabel = 'Button name (empty = use the text):'; renameAsk = 'New name for the button:'; renameTitle = 'Rename button'
        firstRun = 'Click the menu button to add buttons'
        setIcon = 'Set icon...'; iconTitle = 'Set icon'
        iconAsk = "Icon name (empty = show text label instead).`nAvailable: {0}"
        toggleMode = 'On/off (toggle) mode'
        tipToggle = 'toggle on/off'
        editText = 'Edit text/prompt...'; editTextTitle = 'Edit button text'
        groupTitle = 'Move to group'; groupAsk = 'Group name (empty = no group):'
        groupNew = 'New group...'; groupNone = 'No group'
        moveBar = 'Move to bar'; sideSize = 'Button size'; followScale = 'Side bars follow display scaling';bar_row = 'Control row'; bar_left = 'Left side'; bar_right = 'Right side'
        moveUp = 'Move up'; moveDown = 'Move down'
        dissolve = 'Dissolve group'
        colours = 'Colours'; colDefault = 'Default'
        kind_text = 'Prompts'; kind_command = 'Commands'; kind_group = 'Groups'
        kind_toggle = 'Toggles'
        col_gray = 'Grey'; col_blue = 'Blue'; col_green = 'Green'
        col_amber = 'Amber'; col_red = 'Red'; col_purple = 'Purple'
        dlgOk = 'OK'; dlgCancel = 'Cancel'
    }
    da = @{
        rename = 'Omdøb…'; moveLeft = 'Flyt til venstre'; moveRight = 'Flyt til højre'; remove = 'Fjern denne knap'
        pinNew = 'Pin ny knap'; custom = 'Andet: skriv selv…'; onlyChat = 'Kun denne chat'; globalScope = 'Global (alle chats)'
        closePanel = 'Luk panelet'; language = 'Sprog'
        confirm = 'Bekræft?'; gripTip = 'Klik: menu'
        dupPin = 'Kommandoen er allerede pinnet i dette scope.'
        tipGlobal = 'Global'; tipChatOnly = 'Kun i denne chat'; tipChatIn = 'Kun i chatten: {0}'
        tipSends = 'skriver og sender'; tipInserts = 'indsætter kun tekst'; tipRemove = 'Højreklik: omdøb / flyt / fjern'
        tipGroup = 'Gruppe med {0}'; tipGroupHint = 'Hold musen over for at åbne - højreklik: omdøb / vælg ikon'
        tipShift = 'Shift-klik: indsæt uden at sende'
        sendBlank = 'Ikke sendt: denne knap har ingen tekst at sende. Tjek dens tekst i buttons.json.'
        sendNoClipboard = 'Ikke sendt: udklipsholderen var utilgængelig, så intet blev indsat. Beskedfeltet blev ikke ændret.'
        sendMismatch = 'Ikke sendt: indsættelsen landede ikke som forventet. Tjek beskedfeltet før du sender - der kan stå noget andet i det.'
        sendUnverified = 'Ikke sendt: kunne ikke læse beskedfeltet for at bekræfte indsættelsen. Intet blev afsendt.'
        sendNoPane = 'Ikke sendt: panelet kunne ikke afgøre hvilken chat denne knap hører til, så det undlod at sende til den forkerte. Klik på chatten, og prøv igen.'
        sendFocusLost = 'Ikke afsendt: teksten blev indsat korrekt, men markøren forlod beskedfeltet, før den kunne sendes. Teksten er klar - tryk Enter for at sende den.'
        clipHeld = 'Din udklipsholder holdes stadig tilbage. Indsættelsen blev aldrig bekræftet, så knappens tekst skal blive liggende, indtil Claude læser den - lægger vi dit eget indhold tilbage nu, kan det blive indsat i chatten. Kopiér hvad som helst for at få din udklipsholder tilbage.'
        clipBack = 'Du har fået din udklipsholder tilbage: indsættelsen landede til sidst, så indholdet fra før klikket er gendannet.'
        clipDropped = 'Din udklipsholder blev IKKE gendannet: du kopierede noget andet, mens den var holdt tilbage, og at overskrive det ville have mistet det. Det gamle indhold er væk.'
        sendLeaseOpen = 'Ikke sendt: det forrige klik holder stadig din udklipsholder, og en ny afsendelse nu ville kassere sikkerhedskopien af den. Vent til den første er færdig, eller kopiér noget for at frigive den.'
        noActive = 'Panelet kan ikke afgøre hvilken chat der er aktiv lige nu (send en besked i chatten først). Knappen blev IKKE pinnet.'
        removeAmbiguous = 'Ikke fjernet: to eller flere knapper har præcis samme navn, tekst og scope, så panelet kan ikke afgøre hvilken du klikkede på. Omdøb eller ret teksten på den ene først. Intet blev ændret.'
        cfgClobber = 'Ikke gemt: buttons.json blev ændret af noget andet mens denne redigering blev lavet, så panelet undlod at overskrive den. Den ændring du lige lavede blev kasseret - filen blev ikke. Panelet har genindlæst; prøv igen.'
        pinTitle = 'Pin ny knap'; askText = 'Tekst/kommando knappen skal skrive (f.eks. /min-command eller almindelig tekst):'
        askLabel = 'Knappens navn (tom = brug teksten):'; renameAsk = 'Nyt navn til knappen:'; renameTitle = 'Omdøb knap'
        firstRun = 'Klik på menuknappen for at tilføje knapper'
        setIcon = 'Vælg ikon…'; iconTitle = 'Vælg ikon'
        iconAsk = "Ikon-navn (tom = vis tekst i stedet).`nMulige: {0}"
        toggleMode = 'On/off-tilstand (toggle)'
        tipToggle = 'tænd/sluk'
        editText = 'Redigér tekst/prompt…'; editTextTitle = 'Redigér knappens tekst'
        groupTitle = 'Flyt til gruppe'; groupAsk = 'Gruppenavn (tomt = ingen gruppe):'
        groupNew = 'Ny gruppe...'; groupNone = 'Ingen gruppe'
        moveBar = 'Flyt til bjælke'; sideSize = 'Knapstørrelse'; followScale = 'Sidebjælker følger skærmskalering';bar_row = 'Knaprækken'; bar_left = 'Venstre side'; bar_right = 'Højre side'
        moveUp = 'Flyt op'; moveDown = 'Flyt ned'
        dissolve = 'Opløs gruppe'
        colours = 'Farver'; colDefault = 'Standard'
        kind_text = 'Prompts'; kind_command = 'Kommandoer'; kind_group = 'Grupper'
        kind_toggle = 'Kontakter'
        col_gray = 'Grå'; col_blue = 'Blå'; col_green = 'Grøn'
        col_amber = 'Rav'; col_red = 'Rød'; col_purple = 'Lilla'
        dlgOk = 'OK'; dlgCancel = 'Annuller'
    }
}
function L([string]$k) { $script:strings[$script:lang][$k] }

# Save ONLY the panel's own fields - merge against a fresh file so /pin edits are never overwritten
function Save-PanelState {
    # M7: only release a mutex we actually acquired. WaitOne returns $false on timeout (releasing
    # then would throw). AbandonedMutexException is thrown WHILE granting ownership (a prior holder
    # died without releasing) - we DO own it in that case, so treat it as held.
    $held = $false
    try { $held = $script:cfgLock.WaitOne(2000) }
    catch [System.Threading.AbandonedMutexException] { $held = $true }
    catch { $held = $false }
    if (-not $held) { Write-CkLog 'Config lock busy - skipped panel-state save'; return }
    try {
        $fresh = Read-FreshConfig
        if (-not $fresh) { return }
        $expect = $script:cfgReadRaw   # snapshot NOW: any later read would move the baseline
        $fresh | Add-Member -NotePropertyName schemaVersion -NotePropertyValue 1 -Force
        $fresh | Add-Member -NotePropertyName targetTitle -NotePropertyValue $targetTitle -Force
        $fresh | Add-Member -NotePropertyName targetProcess -NotePropertyValue $targetProcess -Force
        $fresh | Add-Member -NotePropertyName lang -NotePropertyValue $script:lang -Force
        $fresh | Add-Member -NotePropertyName relX -NotePropertyValue ([Math]::Round($script:relX, 4)) -Force
        $fresh | Add-Member -NotePropertyName tipsOff -NotePropertyValue ([bool]$script:tipsOff) -Force
        # Strip is statically docked; drop any legacy free-placement / offset fields.
        foreach ($legacy in @('freeX', 'freeY', 'x', 'y', 'offsetX', 'offsetY', 'offsetBottom')) { $fresh.PSObject.Properties.Remove($legacy) }
        [void](Write-ConfigAtomic $fresh $expect)
    } finally { [void]$script:cfgLock.ReleaseMutex(); Notify-ConfigClobber }
}

# A refused write must be SEEN. Returning $false into a caller that does nothing with it is the
# exact failure this project has already shipped twice: the click did nothing, nothing said so,
# and the edit was gone. Reload as well - after a conflict the bar is showing a version that
# lost, and letting the user keep editing that stale view just queues up the next conflict.
#
# Called from the FINALLY of each writer, i.e. after ReleaseMutex: Rebuild-Buttons walks the
# whole UI and Show-SendWarning pumps a form, and neither should run holding the config lock.
function Notify-ConfigClobber {
    if (-not $script:cfgClobber) { return }
    $script:cfgClobber = $false
    try { $again = Read-FreshConfig; if ($again) { $script:config = $again } } catch {}
    try { Rebuild-Buttons } catch {}
    try { Show-SendWarning (L 'cfgClobber') } catch {}
}

# Transform the buttons array against a FRESH file (merge, don't overwrite) and update memory
function Update-Buttons([scriptblock]$transform) {
    $held = $false
    try { $held = $script:cfgLock.WaitOne(2000) }
    catch [System.Threading.AbandonedMutexException] { $held = $true }
    catch { $held = $false }
    if (-not $held) { Write-CkLog 'Config lock busy - button change not saved'; return $false }
    try {
        $fresh = Read-FreshConfig
        if (-not $fresh) { return $false }
        $expect = $script:cfgReadRaw   # snapshot NOW: the transform below may read the file again
        $fresh.buttons = @(& $transform @($fresh.buttons))
        # A group is DEFINED by its members. Once the last one leaves, its saved icon/label is
        # an orphan: it showed up in "Move to group" as a group that renders nowhere. Pruned
        # here so every path that edits buttons is covered, rather than at each callsite.
        try {
            if ($fresh.PSObject.Properties['groups'] -and $fresh.groups) {
                $live = @{}
                foreach ($b in $fresh.buttons) { $g = [string]$b.group; if ($g) { $live[$g] = $true } }
                foreach ($prop in @($fresh.groups.PSObject.Properties)) {
                    if (-not $live.ContainsKey($prop.Name)) { $fresh.groups.PSObject.Properties.Remove($prop.Name) }
                }
            }
        } catch {}
        if (Write-ConfigAtomic $fresh $expect) { $script:config = $fresh; return $true }
        return $false
    } finally { [void]$script:cfgLock.ReleaseMutex(); Notify-ConfigClobber }
}

# Same lock + atomic write as Update-Buttons, but the transform sees the WHOLE config.
# Groups live under config.groups (not in the buttons array), so their icon and label are
# unreachable through Update-Buttons - which is why "Set icon..." on a group used to save
# nothing at all.
function Update-Config([scriptblock]$transform) {
    $held = $false
    try { $held = $script:cfgLock.WaitOne(2000) }
    catch [System.Threading.AbandonedMutexException] { $held = $true }
    catch { $held = $false }
    if (-not $held) { Write-CkLog 'Config lock busy - change not saved'; return $false }
    try {
        $fresh = Read-FreshConfig
        if (-not $fresh) { return $false }
        $expect = $script:cfgReadRaw   # snapshot NOW, before the transform can trigger another read
        $fresh = & $transform $fresh
        # Check the SHAPE, not just truthiness. `-not $fresh` rejects only $null/''/0, so a
        # transform that returned a string wrote "totally not a config" straight over
        # buttons.json and destroyed every pinned button - after which the panel falls back to
        # defaults, so it reads to the user as a spontaneous reset rather than as a failure.
        # A transform emitting one stray object also makes this an Object[], which serialises as
        # a top-level JSON array that Read-FreshConfig accepts as truthy and every later write
        # then throws on.
        #
        # The `buttons` VALUE is checked too, not just its presence. Presence alone measurably
        # let PSCO{buttons=$null}, PSCO{buttons='hello'} and PSCO{buttons=42} through, each of
        # which serialises over buttons.json and loses every pinned button just as surely as the
        # string case above.
        #
        # NOT `-is [array]`, deliberately: PS 5.1 unrolls a single-element array on return from a
        # scriptblock, so a transform that filters two buttons down to one hands back a BARE
        # PSCustomObject (measured: `{"buttons":{"label":"A"}}`). Demanding an array here would
        # refuse - and thereby destroy - every legitimate one-button config. Reject only the
        # things a buttons collection can never be: a string, a number, a bool, or $null.
        #
        # A hashtable @{buttons=@()} is also refused, even though ConvertTo-Json handles it. That
        # is intentional, not an oversight in the check: $fresh becomes $script:config, and the
        # config code reaches into it with .PSObject.Properties['...'], which is measurably BLIND
        # to dictionary keys - on a hashtable carrying a real `groups` map, Set-GroupProp's
        # existence test reports false and takes the "create it" branch, overwriting the user's
        # groups. $fresh always originates from ConvertFrom-Json as a PSCustomObject anyway, so
        # nothing shipped produces one; accepting it would only admit an untested shape.
        # No separate "is it a single object?" test, deliberately. The obvious one -
        #   $fresh -is [array] / -is [string] / -is [ValueType]
        # - is unreachable dead code, proven by mutation: deleting it entirely leaves the suite
        # green, because .PSObject.Properties['buttons'] already returns nothing for a string, a
        # number, an array of configs OR a hashtable, so all four are refused one line further
        # down anyway. (The ORIGINAL guard's `-is [array]` arm was redundant for the same reason.)
        # An untestable branch that looks like a safety net is how this file grew checks that
        # could not fail, so it is gone rather than kept for reassurance.
        # The $null test stays: it is the one that is NOT redundant, because dereferencing
        # .PSObject on $null is an error rather than a miss.
        $shapeOk = $false
        if ($null -ne $fresh) {
            $bp = $fresh.PSObject.Properties['buttons']
            if ($bp) {
                $bv = $bp.Value
                $shapeOk = ($null -ne $bv) -and -not ($bv -is [string]) -and -not ($bv -is [ValueType])
            }
        }
        if (-not $shapeOk) {
            Write-CkLog 'Config transform returned an unusable shape - change not saved'
            return $false
        }
        if (Write-ConfigAtomic $fresh $expect) { $script:config = $fresh; return $true }
        return $false
    } finally { [void]$script:cfgLock.ReleaseMutex(); Notify-ConfigClobber }
}

# Set one property on a group definition, creating the groups map / entry as needed.
function Set-GroupProp([string]$name, [string]$prop, $value) {
    if (-not $name) { return $false }
    Update-Config {
        param($cfg)
        if (-not $cfg.PSObject.Properties['groups'] -or -not $cfg.groups) {
            $cfg | Add-Member -NotePropertyName groups -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        # Resolve against the FRESH file, not the in-memory config: this is the one place that
        # can mint a new key under config.groups.
        #
        # The failure this prevents, measured rather than assumed: Add-Member -Force matches
        # property names CASE-INSENSITIVELY, so adding "deploy" beside an existing "Deploy" does
        # not produce two keys at all - it RENAMES the existing one and overwrites its value.
        #   @{Deploy=@{icon='rocket';label='Deploy It'}}  ->  {"deploy":{}}
        # That result round-trips through ConvertFrom-Json perfectly well, so nothing ever
        # errors; the group's icon and label are simply gone, and the group silently reverts to
        # an unstyled default. (An earlier version of this comment claimed the write produced
        # JSON that PS 5.1 could not parse. It cannot - that is a different bug, noted at
        # Read-FreshConfig, where a HAND-EDITED file really does carry both keys and really does
        # throw 'duplicated keys'. Only the hand-edited case is unreadable.)
        # Reuse the existing casing instead, which is also what the user sees on the bar.
        $key = $null
        foreach ($p in $cfg.groups.PSObject.Properties) { if ($p.Name -eq $name) { $key = $p.Name; break } }
        if (-not $key) {
            $key = $name
            $cfg.groups | Add-Member -NotePropertyName $key -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        if ($null -eq $value -or $value -eq '') { $cfg.groups.$key.PSObject.Properties.Remove($prop) }
        else { $cfg.groups.$key | Add-Member -NotePropertyName $prop -NotePropertyValue $value -Force }
        $cfg
    }
}

# ---------- Bars ----------
# A button lives on one of three bars: the control row (default, unchanged) or a vertical strip
# in the pane's left/right margin. Unset means 'row', so every existing config keeps working and
# nothing moves until it is asked to.
$script:ckBars = @('row', 'left', 'right')
function Get-ButtonBar($b) {
    $v = [string]$b.bar
    if ($script:ckBars -contains $v) { return $v }
    return 'row'
}
function Set-ButtonBar($t, [string]$bar) {
    $ok = Update-Buttons {
        param($btns)
        $btns = @($btns)
        $moving = @(); $rest = @()
        foreach ($b in $btns) {
            # Moving a group moves its whole membership, or the group splits across two bars.
            $isTarget = if ($t.__isGroup) { [string]$b.group -eq [string]$t.group } else { Same-Button $b $t }
            if ($isTarget) {
                if ($bar -eq 'row') { $b.PSObject.Properties.Remove('bar') }
                else { $b | Add-Member -NotePropertyName bar -NotePropertyValue $bar -Force }
                # Moving ONE button out of a group takes it out of the group. Keeping the field
                # would collapse it straight back behind the group face on the new bar, so the
                # move would look like it silently did nothing.
                if (-not $t.__isGroup) { $b.PSObject.Properties.Remove('group') }
                $moving += $b
            } else { $rest += $b }
        }
        if ($moving.Count -eq 0) { return $btns }
        # Land at the END of the destination bar's run. Setting the field alone left the button
        # wherever it already sat in the array, so it arrived at the bottom of a side bar and
        # shoved everything already there upward - the opposite of being added.
        $insertAt = -1
        for ($i = 0; $i -lt $rest.Count; $i++) { if ((Get-ButtonBar $rest[$i]) -eq $bar) { $insertAt = $i } }
        if ($insertAt -lt 0) { return @($rest) + @($moving) }
        $out = @()
        for ($i = 0; $i -lt $rest.Count; $i++) {
            $out += $rest[$i]
            if ($i -eq $insertAt) { $out += $moving }
        }
        $out
    }
    if ($ok) { Hide-GroupFlyout; Rebuild-Buttons }
}
function Same-Button($a, $b) {
    # -ceq, not -eq: PowerShell's -eq is case-INSENSITIVE, so "Deploy"/"/deploy prod" matched
    # a genuinely different button "deploy"/"/DEPLOY PROD". Two buttons whose text differs only
    # by case are two different prompts, and treating them as one deleted the wrong one.
    ($a.label -ceq $b.label) -and ($a.text -ceq $b.text) -and ([string]$a.chat -ceq [string]$b.chat)
}

# ---------- Which ROW did the user click? ----------
# label+text+chat is a good enough MATCH but it is not an IDENTITY. Rename button B to "A" and
# retype its text to A's, and the two rows become indistinguishable. "Remove this button" then
# filtered the array with `-not (Same-Button ...)`, so one requested deletion removed BOTH rows -
# two hand-written prompts destroyed, no backup, no undo.
#
# The CLI removal path was hardened for the neighbouring case long ago (Same-Button is -ceq, and
# an ambiguous -RemoveButton refuses with exit 3 rather than guessing). The GUI never got the
# same treatment, and the reason it diverged is worth stating: the CLI is handed a triple and
# genuinely cannot know which row is meant, whereas the GUI *looks* like it is acting on the
# button the user clicked - so the ambiguity was never obvious there, even though the code had
# no more information than the CLI did.
#
# It can have more, though, and without touching the schema. PillButton.Tag holds the very
# object that came out of $script:config.buttons (Build-StripPanel and Build-SideStrip both do
# $btn.Tag = $b), so REFERENCE equality gives the clicked row a precise identity for the life of
# the session. Nothing new is written to buttons.json, so a config written by this version still
# loads on an older one, and an older config still loads here - the two-way path is untouched.
#
# A PERSISTED id was the thorough alternative and was rejected deliberately:
#   - an older panel does not know the field, so on the shared config it would go on deleting
#     both rows anyway - the fix would not travel with the file it changed;
#   - every existing config and every hand-pinned button lacks one, so ids would have to be
#     minted in a migration that REWRITES the user's file at startup, to fix a bug that is not
#     in the file;
#   - the ids would then be one more thing a hand edit can duplicate.
# "Just delete the first match" was rejected too: when the hint is unusable that silently picks
# a row the user did not point at, which is precisely the guessing the CLI already refuses.
function Get-TagIndex($t) {
    # Index of the clicked pill's own row in the CURRENT in-memory array, BY REFERENCE.
    # -1 for a synthetic tag (a group face is built fresh, it is not a row) or if the array has
    # been replaced since the strips were built. -1 is not a failure, it is "no hint".
    try {
        $all = @($script:config.buttons)
        for ($i = 0; $i -lt $all.Count; $i++) {
            if ([Object]::ReferenceEquals($all[$i], $t)) { return $i }
        }
    } catch {}
    return -1
}

# Resolve the clicked pill against a FRESHLY PARSED array. Update-Buttons re-reads the file
# inside the lock, so those are different object instances and the reference hint cannot be used
# directly - and /pin may have changed the file since the strips were built, so the position
# cannot be trusted blindly either. Hence: use the hint only when the row still standing there
# matches by value; otherwise fall back to a UNIQUE value match; and if that is ambiguous say so
# rather than picking one.
# Returns the index, or -1 = no match, -2 = ambiguous (the caller must refuse and tell the user).
function Get-TargetIndex($btns, $t, [int]$hint) {
    $all = @($btns)
    if ($hint -ge 0 -and $hint -lt $all.Count -and (Same-Button $all[$hint] $t)) { return $hint }
    $hits = @()
    for ($i = 0; $i -lt $all.Count; $i++) { if (Same-Button $all[$i] $t) { $hits += $i } }
    if ($hits.Count -gt 1) { return -2 }
    if ($hits.Count -eq 1) { return $hits[0] }
    return -1
}

# GROUP names go the OTHER way: they are matched case-INSENSITIVELY, on purpose, and the
# difference from Same-Button above is not an oversight.
#
# Same-Button is -ceq because a button's label+text IS the prompt that gets sent: "Deploy" and
# "deploy" are two different payloads and treating them as one deleted the wrong one. A group
# name is not a payload. It is a folder label, and it is also a JSON KEY under config.groups -
# and PowerShell 5.1's ConvertFrom-Json THROWS on an object with two keys differing only in
# case. So a case-SENSITIVE group would let the panel write a buttons.json that the panel can
# never read again: every button gone, silently, recoverable only by hand-editing a file the
# user has no reason to suspect. That failure is unrecoverable in the UI; a merge is not.
#
# The cost of case-insensitivity is silent merging, so it is made NOT silent: every entry point
# snaps a typed name onto the casing that already exists, so joining "deploy" to an existing
# "Deploy" visibly files the button under "Deploy" (that is the row that ticks in the menu, and
# that is the face that appears on the bar) instead of quietly creating an invisible rival.
# -eq here is deliberate and load-bearing; do not "fix" it to -ceq without reading the above.
function Resolve-GroupName([string]$name) {
    if (-not $name) { return '' }
    foreach ($n in (Get-GroupNames)) { if ($n -eq $name) { return $n } }
    return $name
}

# ---------- Locked CLI entry points for the /pin and /unpin skills ----------
# The skills used to read buttons.json, think, and write it back by hand. The panel guards
# every write with the Local\ClaudeButtonsConfig mutex and merges against a fresh read - but
# a lock only one of three writers honours is not a lock, and a panel edit landing inside the
# skill's read->write window was silently destroyed. Routing the skills through the SAME
# merge protocol closes that, and costs them nothing: one call instead of three file steps.
# Exits before any UI is built, so this is safe to run headless while the panel is running.
# Bind on PRESENCE, not truthiness: `-AddButton ""` used to be falsy, fall through, and launch
# the whole panel UI - so a caller whose payload path came out empty got a second panel instance
# and exit 0, i.e. "success" for a button that was never written.
if ($PSBoundParameters.ContainsKey('AddButton') -or $PSBoundParameters.ContainsKey('RemoveButton')) {
    if ($PSBoundParameters.ContainsKey('AddButton') -and $PSBoundParameters.ContainsKey('RemoveButton')) {
        [Console]::Error.Write('Pass -AddButton or -RemoveButton, not both.'); exit 2
    }
    # The value is either a PATH to a UTF-8 JSON file or inline JSON. Prefer the file: a button's
    # text can be a multi-paragraph prompt containing quotes and newlines, and those do not
    # survive being passed as a command-line argument through PowerShell. Same reason
    # -PasteProbe takes a file for the same reason.
    $isAdd = $PSBoundParameters.ContainsKey('AddButton')
    $raw = if ($isAdd) { $AddButton } else { $RemoveButton }
    if ([string]::IsNullOrWhiteSpace($raw)) { [Console]::Error.Write('Empty payload argument.'); exit 2 }
    # A mistyped path must say so. Reporting "Invalid JSON" for a missing file sent callers
    # off to retry with inline JSON - the one form that mangles multi-line prompts.
    $looksLikePath = $raw -match '^[A-Za-z]:\\|^\\\\|\.json\s*$'
    if ($looksLikePath -and -not (Test-Path -LiteralPath $raw -PathType Leaf)) {
        [Console]::Error.Write("Payload file not found: $raw"); exit 2
    }
    $payload = if (Test-Path -LiteralPath $raw -PathType Leaf) { [IO.File]::ReadAllText($raw) } else { $raw }
    try { $entry = $payload | ConvertFrom-Json } catch {
        [Console]::Error.Write("Invalid JSON in payload: $($_.Exception.Message)"); exit 2
    }
    if ($null -eq $entry) { [Console]::Error.Write('Payload parsed to null.'); exit 2 }
    # NOTE: Update-Buttons assigns the transform's output to $fresh.buttons UNCONDITIONALLY.
    # There is no "return nothing = leave it alone" contract, so a transform that declines to
    # change anything must still return the FULL array it was given. Returning $null writes
    # a buttons array containing one null entry, i.e. destroys the user's buttons.
    if ($isAdd) {
        if (-not $entry.text) { [Console]::Error.Write('A button needs a "text" field.'); exit 2 }
        if (-not $entry.label) { $entry | Add-Member label ([string]$entry.text) -Force }
        $script:cbAdded = $false
        $ok = Update-Buttons {
            param($btns)
            # Same duplicate rule the panel's own pin menu uses: same text in the same scope.
            $dup = @($btns | Where-Object { $_.text -eq $entry.text -and [string]$_.chat -eq [string]$entry.chat })
            if ($dup.Count -gt 0) { return @($btns) }   # unchanged, NOT null
            $script:cbAdded = $true
            @($btns) + $entry
        }
        if (-not $ok) { [Console]::Error.Write('Could not write buttons.json (locked or unreadable).'); exit 1 }
        if (-not $script:cbAdded) { Write-Output 'DUPLICATE: a button with that text already exists in that scope.'; exit 0 }
        Write-Output "ADDED: $($entry.label)"
        exit 0
    }
    # Refuse an ambiguous delete rather than guessing. Removing "every match" turned one
    # requested deletion into several, and a button's text may be a prompt the user wrote by
    # hand - there is no backup and no undo, so the only safe answer to "which one?" is to ask.
    $script:cbRemoved = 0
    $script:cbAmbiguous = 0
    $ok = Update-Buttons {
        param($btns)
        $all = @($btns)
        $hits = @($all | Where-Object { Same-Button $_ $entry })
        if ($hits.Count -gt 1) { $script:cbAmbiguous = $hits.Count; return $all }   # unchanged
        if ($hits.Count -eq 0) { return $all }                                      # unchanged
        $script:cbRemoved = 1
        $dropped = $false
        @($all | Where-Object {
            if (-not $dropped -and (Same-Button $_ $entry)) { $dropped = $true; $false } else { $true }
        })
    }
    if (-not $ok) { [Console]::Error.Write('Could not write buttons.json (locked or unreadable).'); exit 1 }
    if ($script:cbAmbiguous -gt 1) {
        [Console]::Error.Write("AMBIGUOUS: $($script:cbAmbiguous) buttons match that label/text/scope exactly - refusing to guess which to delete. Nothing was changed.")
        exit 3
    }
    if ($script:cbRemoved -eq 0) { Write-Output 'NOTFOUND: no button matched.'; exit 0 }
    Write-Output "REMOVED: 1"
    exit 0
}

# ---------- Text helpers ----------
$script:btnFont = New-Object System.Drawing.Font('Segoe UI', 11)
$script:compact = $false
$script:padX = S(6)   # tighter side padding so the label can carry a larger font at the same width

# ---------- Icons (built-in Windows icon font - Lucide-style line icons, no downloads) ----------
$fams = @([System.Drawing.FontFamily]::Families | ForEach-Object { $_.Name })
$script:iconFontName = if ($fams -contains 'Segoe Fluent Icons') { 'Segoe Fluent Icons' }
                       elseif ($fams -contains 'Segoe MDL2 Assets') { 'Segoe MDL2 Assets' } else { $null }
$script:iconFont = if ($script:iconFontName) { New-Object System.Drawing.Font($script:iconFontName, 9) } else { $null }
# The side strips get their OWN glyph font, scaled to their own button size.
#
# The glyph font was a fixed 9pt everywhere, and $pillH was described as "padding around the
# icon" - so shrinking a side button shrank its BOX and left the icon exactly as large. That is
# why the side strip kept reading as oversized next to the app's own composer icons even after
# its buttons measured the same as theirs (22px against the app's 20-24): the boxes matched and
# the glyphs did not. 9pt is calibrated for the 27px control row, so scale it by the same ratio
# the button was scaled by, and the icon keeps its proportion instead of its absolute size.
$script:iconFontPanel = $script:iconFont
# The two-letter text a side button shows when it has no icon. It was a fixed 11pt, which was
# fine at 21 px and lost inside the larger sizes; pixels and the same ratio as the glyph keep
# it in proportion to the button at every size, on every monitor. Defined ABOVE
# Update-PanelIconFont, which calls it and runs at load time.
$script:sideTextFont = $null
function Update-SideTextFont {
    if ($script:sideTextFont) { $script:sideTextFont.Dispose() }
    $script:sideTextFont = New-Object System.Drawing.Font('Segoe UI', [Math]::Max(8.0, (Get-SideBtnPx) * 0.45), [System.Drawing.GraphicsUnit]::Pixel)
}
function Update-PanelIconFont {
    # First, so the text font follows the size even when no icon font is installed.
    Update-SideTextFont
    if (-not $script:iconFontName) { return }
    # PIXELS, not points. A point size is resolved against the target's DPI, so the same font
    # object draws a bigger glyph on a 144-DPI monitor than on a 96-DPI one - the very thing the
    # side strip is not supposed to do. The button beside it is a fixed pixel size, so the glyph
    # has to be one too, or the two drift apart as the window moves between screens.
    # 0.45 is the ratio the control row uses (9pt renders ~12px inside its 27px button) and it is
    # the proportion the panel's owner approved on screen.
    # Of the row's REAL button, S(btnLogical) - the size $pillH gives it. Taken from the unscaled
    # btnLogical, the glyph ignored the display scale while its button followed it: at 150 % a
    # 14 px glyph sat in a 48 px button, visibly smaller than the side bars' 22 px glyph in the
    # same 48 px button, and the owner saw the row "not following the screen's magnification".
    $px = [Math]::Max(6.0, (S $script:btnLogical) * 0.45)
    if ($script:iconFontPanel -and $script:iconFontPanel -ne $script:iconFont) { $script:iconFontPanel.Dispose() }
    $script:iconFontPanel = New-Object System.Drawing.Font($script:iconFontName, $px, [System.Drawing.GraphicsUnit]::Pixel)
    # The SIDE bars' glyphs get their own font, sized from their own button (Get-SideBtnPx).
    # iconFontPanel also draws the control row and the flyouts (Set-PillFace) and follows THEIR
    # button, never sideFollowScale - a setting about the side bars only (review round 2 of
    # 1.11.4). With that setting on, the two are the same size: both buttons are S(btnLogical).
    $sidePx = [Math]::Max(6.0, (Get-SideBtnPx) * 0.45)
    if ($script:iconFontSide) { $script:iconFontSide.Dispose() }
    $script:iconFontSide = New-Object System.Drawing.Font($script:iconFontName, $sidePx, [System.Drawing.GraphicsUnit]::Pixel)
}
$script:iconFontSide = $null
# Called once here rather than at the knob, because the knob is read long before the font
# families are enumerated - reading it there would size a font that does not exist yet.
Update-PanelIconFont
# Lucide-style names -> glyph codepoints (shared between Fluent Icons and MDL2 Assets)
$script:iconMap = @{
    'mic'='E720'; 'power'='E7E8'; 'play'='E768'; 'pause'='E769'; 'stop'='E71A'
    'refresh'='E72C'; 'check'='E73E'; 'x'='E711'; 'trash'='E74D'; 'settings'='E713'
    'search'='E721'; 'save'='E74E'; 'code'='E943'; 'bug'='EBE8'; 'star'='E734'
    'pin'='E718'; 'send'='E724'; 'bell'='EA8F'; 'clock'='E823'; 'sun'='E706'
    'moon'='E708'; 'zap'='E945'; 'home'='E80F'; 'folder'='E8B7'; 'camera'='E722'
    'edit'='E70F'; 'plus'='E710'; 'download'='E896'; 'upload'='E898'; 'user'='E77B'
    'mail'='E715'; 'globe'='E774'; 'lock'='E72E'; 'heart'='EB51'; 'flag'='E7C1'
    'calendar'='E787'; 'phone'='E717'; 'broom'='EA99'; 'terminal'='E756'; 'shield'='EA18'
    'copy'='E8C8'; 'link'='E71B'
    # help / status
    'help'='E9CE'; 'question'='E897'; 'info'='E946'; 'warning'='E7BA'; 'error'='E783'
    # actions / editing
    'sync'='E895'; 'filter'='E71C'; 'list'='E8FD'; 'eye'='E7B3'; 'undo'='E7A7'
    'redo'='E7A6'; 'clipboard'='E77F'; 'file'='E7C3'; 'keyboard'='E765'; 'bulb'='EA80'
    # chat / feedback
    'comment'='E90A'; 'message'='E8BD'; 'thumbup'='E8E1'; 'thumbdown'='E8E0'; 'more'='E712'
    # arrows / navigation
    'arrow-right'='E72A'; 'arrow-left'='E72B'; 'arrow-up'='E70E'; 'arrow-down'='E70D'
    'up'='E74A'; 'down'='E74B'; 'chevron-left'='E76B'; 'chevron-right'='E76C'
    'expand'='E740'; 'collapse'='E73F'; 'move'='E7C2'; 'menu'='E700'; 'grid'='E75F'
    # notes / documents
    'note'='E70B'; 'document'='E729'; 'text'='E7BC'; 'book'='E736'; 'archive'='E7B8'
    'tag'='E75C'; 'attach'='E723'; 'checklist'='E762'; 'brackets'='E799'; 'cut'='E77A'
    # media / image
    'image'='E7AA'; 'video'='E714'; 'crop'='E7A8'; 'palette'='E790'; 'brush'='E754'
    'contrast'='E7A1'; 'volume'='E767'; 'mute'='E74F'; 'headphones'='E7F6'; 'record'='E7C8'
    # people / social
    'people'='E716'; 'contacts'='E779'; 'badge'='E780'; 'smile'='E76E'; 'chat'='E7E7'
    'share'='E72D'; 'megaphone'='E789'; 'gift'='E74C'; 'cart'='E7BF'
    # devices / system
    'monitor'='E770'; 'laptop'='E75B'; 'mobile'='E72F'; 'mouse'='E75E'; 'devices'='E703'
    'wifi'='E701'; 'bluetooth'='E702'; 'cloud'='E753'; 'print'='E749'; 'game'='E7FC'
    'car'='E7EC'; 'plane'='E709'; 'building'='E731'
    # actions / state
    'sparkle'='E794'; 'target'='E759'; 'sliders'='E78A'; 'zoom-in'='E71E'; 'zoom-out'='E71F'
    'unlock'='E785'; 'block'='E733'; 'reset'='E777'; 'logout'='E7F2'; 'alarm'='E781'
    'bell-off'='E7ED'; 'star-fill'='E735'; 'location'='E707'; 'translate'='E775'
    'accessibility'='E776'; 'education'='E7BE'; 'click'='E7C9'
}
# Dark single-line input dialog (replaces the plain white VB InputBox). Returns $null on cancel.
function Show-InputDialog([string]$title, [string]$message, [string]$default) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'; $dlg.TopMost = $true
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(40, 39, 37)
    $dlg.ClientSize = New-Object System.Drawing.Size((S 420), (S 122))
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $message
    $lbl.ForeColor = [System.Drawing.Color]::FromArgb(214, 210, 202)
    $lbl.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $lbl.Location = New-Object System.Drawing.Point((S 12), (S 12))
    $lbl.AutoSize = $true; $lbl.MaximumSize = New-Object System.Drawing.Size((S 396), 0)
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Text = $default
    $tb.BackColor = [System.Drawing.Color]::FromArgb(30, 29, 28)
    $tb.ForeColor = [System.Drawing.Color]::FromArgb(220, 216, 208)
    $tb.BorderStyle = 'FixedSingle'
    $tb.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $tb.Location = New-Object System.Drawing.Point((S 12), (S 52))
    $tb.Size = New-Object System.Drawing.Size((S 396), (S 24))
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = L 'dlgOk'; $ok.DialogResult = 'OK'
    $ok.FlatStyle = 'Flat'; $ok.BackColor = [System.Drawing.Color]::FromArgb(62, 60, 56); $ok.ForeColor = $tb.ForeColor
    $ok.Location = New-Object System.Drawing.Point((S 230), (S 86)); $ok.Size = New-Object System.Drawing.Size((S 85), (S 28))
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = L 'dlgCancel'; $cancel.DialogResult = 'Cancel'
    $cancel.FlatStyle = 'Flat'; $cancel.BackColor = $ok.BackColor; $cancel.ForeColor = $tb.ForeColor
    $cancel.Location = New-Object System.Drawing.Point((S 323), (S 86)); $cancel.Size = New-Object System.Drawing.Size((S 85), (S 28))
    $dlg.Controls.AddRange(@($lbl, $tb, $ok, $cancel))
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    $dlg.add_Shown({ [CkWin]::DarkTitle($this.Handle); $this.Activate(); $this.BringToFront(); $tb.SelectAll(); $tb.Focus() })
    $res = $dlg.ShowDialog()
    $out = if ($res -eq 'OK') { $tb.Text } else { $null }
    $dlg.Dispose()
    return $out
}

# Dark multiline text dialog (for long standard prompts). Returns $null on cancel.
function Show-TextDialog([string]$title, [string]$message, [string]$default) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(40, 39, 37)
    $dlg.ClientSize = New-Object System.Drawing.Size((S 460), (S 250))
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $message
    $lbl.ForeColor = [System.Drawing.Color]::FromArgb(214, 210, 202)
    $lbl.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $lbl.Location = New-Object System.Drawing.Point((S 12), (S 10))
    $lbl.Size = New-Object System.Drawing.Size((S 436), (S 20))
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Multiline = $true
    $tb.AcceptsReturn = $true
    $tb.ScrollBars = 'Vertical'
    $tb.Text = $default
    $tb.BackColor = [System.Drawing.Color]::FromArgb(30, 29, 28)
    $tb.ForeColor = [System.Drawing.Color]::FromArgb(220, 216, 208)
    $tb.BorderStyle = 'FixedSingle'
    $tb.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $tb.Location = New-Object System.Drawing.Point((S 12), (S 34))
    $tb.Size = New-Object System.Drawing.Size((S 436), (S 168))
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = L 'dlgOk'; $ok.DialogResult = 'OK'
    $ok.FlatStyle = 'Flat'; $ok.BackColor = [System.Drawing.Color]::FromArgb(62, 60, 56); $ok.ForeColor = $tb.ForeColor
    $ok.Location = New-Object System.Drawing.Point((S 270), (S 212)); $ok.Size = New-Object System.Drawing.Size((S 85), (S 28))
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = L 'dlgCancel'; $cancel.DialogResult = 'Cancel'
    $cancel.FlatStyle = 'Flat'; $cancel.BackColor = $ok.BackColor; $cancel.ForeColor = $tb.ForeColor
    $cancel.Location = New-Object System.Drawing.Point((S 363), (S 212)); $cancel.Size = New-Object System.Drawing.Size((S 85), (S 28))
    $dlg.Controls.AddRange(@($lbl, $tb, $ok, $cancel))
    $dlg.AcceptButton = $null   # Enter inserts a newline in the textbox; click OK to accept
    $dlg.CancelButton = $cancel
    $dlg.add_Shown({ [CkWin]::DarkTitle($this.Handle); [CkWin]::DarkScroll($tb.Handle); $this.Activate(); $this.BringToFront() })
    $res = $dlg.ShowDialog()
    $out = if ($res -eq 'OK') { $tb.Text } else { $null }
    $dlg.Dispose()
    return $out
}

function Get-IconGlyph([string]$name) {
    if (-not $script:iconFont -or [string]::IsNullOrWhiteSpace($name)) { return $null }
    $n = $name.Trim().ToLower()
    if ($script:iconMap.ContainsKey($n)) { return [string][char][Convert]::ToInt32($script:iconMap[$n], 16) }
    if ($n -match '^[0-9a-f]{4}$') { return [string][char][Convert]::ToInt32($n, 16) }  # raw codepoint for power users
    return $null
}

# Visual icon picker: a grid of the actual glyphs. Returns the chosen name,
# '' for "no icon (text label)", or $null on cancel.
# Fuzzy match score for the icon search: lower is better, $null means "no match".
# Ranks exact > prefix > substring > subsequence (chars in order with gaps), so typing
# "arw" finds arrow-* and "img" finds image without needing the exact name.
function Get-IconMatchScore([string]$needle, [string]$name) {
    if ([string]::IsNullOrWhiteSpace($needle)) { return 0 }
    $n = ($needle.Trim().ToLower() -replace '\s', '')
    $h = $name.ToLower()
    if ($h -eq $n) { return 0 }
    if ($h.StartsWith($n)) { return 1 }
    $idx = $h.IndexOf($n)
    if ($idx -ge 0) { return 10 + $idx }
    $i = 0; $gaps = 0; $last = -1
    for ($k = 0; $k -lt $h.Length -and $i -lt $n.Length; $k++) {
        if ($h[$k] -eq $n[$i]) {
            if ($last -ge 0) { $gaps += ($k - $last - 1) }
            $last = $k; $i++
        }
    }
    if ($i -eq $n.Length) { return 100 + $gaps }
    return $null
}

# Repopulate the picker grid, filtered by the search box. Plain function using $script:
# state - NOT a closure: GetNewClosure() rebinds $script: to the closure's own module scope,
# which silently broke $script:iconDlg/$script:iconPick inside the click handler.
function Fill-IconGrid {
    $flow = $script:iconFlow
    if (-not $flow) { return }
    $q = [string]$script:iconSearch.Text
    $flow.SuspendLayout()
    $old = @($flow.Controls)
    $flow.Controls.Clear()
    foreach ($o in $old) { $o.Dispose() }
    # Best match first; "No icon" only on an empty query so it never outranks a real hit.
    $matches = if ([string]::IsNullOrWhiteSpace($q)) { $script:iconEntries } else {
        $script:iconEntries | Where-Object { $_.name } |
            ForEach-Object { $sc = Get-IconMatchScore $q $_.name; if ($null -ne $sc) { [pscustomobject]@{ e = $_; s = $sc } } } |
            Sort-Object s, @{ e = { $_.e.name } } | ForEach-Object { $_.e }
    }
    foreach ($e in @($matches)) {
        $ib = New-Object System.Windows.Forms.Button
        $ib.Width = S 46; $ib.Height = S 46
        $ib.Margin = New-Object System.Windows.Forms.Padding((S 3))
        $ib.FlatStyle = 'Flat'; $ib.FlatAppearance.BorderSize = 0
        $ib.BackColor = if ($e.name -eq $script:iconCurrent) { [System.Drawing.Color]::FromArgb(120, 88, 44) } else { [System.Drawing.Color]::FromArgb(52, 51, 48) }
        $ib.ForeColor = [System.Drawing.Color]::FromArgb(224, 220, 212)
        if ($e.glyph) {
            # Draw the glyph with the SAME faux-bold the strip uses, so the picker previews the
            # true stroke weight; the offset scales with this larger font to match proportionally.
            $ib.Font = $script:iconBig; $ib.Text = ''
            $ib.add_Paint({
                param($src, $pe)
                $gl = Get-IconGlyph ([string]$this.Tag)
                if (-not $gl) { return }
                $gr = $pe.Graphics
                $gr.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
                $sf = New-Object System.Drawing.StringFormat
                $sf.Alignment = [System.Drawing.StringAlignment]::Center
                $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
                $br = New-Object System.Drawing.SolidBrush($this.ForeColor)
                $o = 0.3 * ($this.Font.Size / 9.0)
                foreach ($d in @(@(-$o, 0.0), @($o, 0.0), @(0.0, -$o), @(0.0, $o), @(0.0, 0.0))) {
                    $r = New-Object System.Drawing.RectangleF($d[0], $d[1], $this.Width, $this.Height)
                    $gr.DrawString($gl, $this.Font, $br, $r, $sf)
                }
                $br.Dispose(); $sf.Dispose()
            })
        }
        else { $ib.Font = New-Object System.Drawing.Font('Segoe UI', 7.5); $ib.Text = 'abc' }
        $ib.Tag = $e.name
        # No closure: $this must resolve to the clicked button at event time, and $script: must
        # reach the real script scope so the dialog refs below are visible.
        $ib.add_Click({ $script:iconPick = [string]$this.Tag; $script:iconDlg.DialogResult = 'OK'; $script:iconDlg.Close() })
        $script:iconTip.SetToolTip($ib, $(if ($e.name) { $e.name } else { 'No icon (text label)' }))
        [void]$flow.Controls.Add($ib)
    }
    $flow.ResumeLayout()
}

function Show-IconPicker([string]$current) {
    if (-not $script:iconFont) { return $null }
    $dlg = New-Object System.Windows.Forms.Form
    $script:iconDlg = $dlg
    $dlg.Text = L 'iconTitle'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterScreen'; $dlg.TopMost = $true
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(40, 39, 37)
    $dlg.ClientSize = New-Object System.Drawing.Size((S 400), (S 356))
    $search = New-Object System.Windows.Forms.TextBox
    $search.Location = New-Object System.Drawing.Point((S 8), (S 8))
    $search.Size = New-Object System.Drawing.Size((S 384), (S 24))
    $search.BackColor = [System.Drawing.Color]::FromArgb(30, 29, 28)
    $search.ForeColor = [System.Drawing.Color]::FromArgb(224, 220, 212)
    $search.BorderStyle = 'FixedSingle'
    $search.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.Location = New-Object System.Drawing.Point((S 8), (S 40))
    $flow.Size = New-Object System.Drawing.Size((S 384), (S 272))
    $flow.AutoScroll = $true
    $flow.BackColor = $dlg.BackColor
    $script:iconPick = $null
    $script:iconBig = New-Object System.Drawing.Font($script:iconFontName, 15)
    $script:iconTip = New-Object System.Windows.Forms.ToolTip   # one shared tooltip, not one per icon
    $script:iconSearch = $search
    $script:iconFlow = $flow
    $script:iconCurrent = $current
    # "No icon" first, then all mapped icons
    $script:iconEntries = @(@{ name = ''; glyph = $null }) + (@($script:iconMap.Keys) | Sort-Object | ForEach-Object { @{ name = $_; glyph = (Get-IconGlyph $_) } })
    Fill-IconGrid                                     # initial (unfiltered) grid
    $search.add_TextChanged({ Fill-IconGrid })        # live fuzzy filter as you type
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = L 'dlgCancel'; $cancel.DialogResult = 'Cancel'
    $cancel.FlatStyle = 'Flat'; $cancel.BackColor = [System.Drawing.Color]::FromArgb(62, 60, 56)
    $cancel.ForeColor = [System.Drawing.Color]::FromArgb(220, 216, 208)
    $cancel.Location = New-Object System.Drawing.Point((S 300), (S 320)); $cancel.Size = New-Object System.Drawing.Size((S 92), (S 28))
    $dlg.Controls.AddRange(@($search, $flow, $cancel))
    $dlg.CancelButton = $cancel
    # Make sure the dialog appears in front and takes focus (the panel window never activates,
    # so a child dialog can otherwise open behind and block the panel modally out of sight).
    $dlg.add_Shown({ [CkWin]::DarkTitle($this.Handle); [CkWin]::DarkScroll($script:iconFlow.Handle); $this.Activate(); $this.BringToFront() })
    $res = $dlg.ShowDialog()
    $out = if ($res -eq 'OK') { $script:iconPick } else { $null }
    $script:iconTip.Dispose(); $script:iconBig.Dispose()
    $dlg.Dispose()
    $script:iconDlg = $null; $script:iconFlow = $null; $script:iconSearch = $null; $script:iconEntries = $null
    return $out
}

# (removed: the Escape-SendKeys note - there is no typing path any more, see the top)


function Get-ShortLabel($b) {
    if ($b.short) { return [string]$b.short }
    $l = [string]$b.label
    $first = ($l -split ' ')[0]
    if ($first.Length -le 8) { return $first }
    return $l.Substring(0, 8) + [char]0x2026
}

function Get-DisplayLabel($b) {
    if ($script:compact) { Get-ShortLabel $b } else { [string]$b.label }
}

function Get-PillWidth([string]$label) {
    ([System.Windows.Forms.TextRenderer]::MeasureText($label, $script:btnFont)).Width + 2 * $script:padX
}

# Same formula Rebuild-Buttons uses, so the compact switch triggers precisely.
# It must measure what Build-StripPanel actually PUTS on the row, and nothing else. It used to
# sum every visible button regardless of bar and count each group member separately, so moving
# buttons to a side bar or collapsing them into one group did not shrink the measurement at
# all: the row still measured as if nothing had moved, compact mode latched on, and the labels
# that were still on the row shrank for no reason.
function Get-StripWidth([bool]$useShort) {
    $total = 4 * (S 2) + (S 8)   # panel padding + safety margin
    if ($script:kebabBar -eq 'row') { $total += (S 14) }   # the grip, only when it is on the row
    $seenGroup = @{}
    foreach ($b in $script:config.buttons) {
        if (-not (Test-ChatButtonVisible $b)) { continue }
        if ((Get-ButtonBar $b) -ne 'row') { continue }   # drawn by a side strip, not this row
        # A group occupies ONE face on the row, taking the position of its first member; the
        # rest collapse behind it. Measure the group button (Get-GroupDef is what Build-
        # StripPanel resolves its face from), then skip every later member of that group.
        $face = $b
        $gname = [string]$b.group
        if ($gname) {
            if ($seenGroup.ContainsKey($gname)) { continue }
            $seenGroup[$gname] = $true
            $def = Get-GroupDef $gname
            $face = [pscustomobject]@{ label = $def.label; short = $def.short; icon = $def.icon }
        }
        if ($face.icon -and (Get-IconGlyph ([string]$face.icon))) {
            $total += $pillH + 2 * (S 2)   # icon buttons are circular: width = height
            continue
        }
        $label = if ($useShort) { Get-ShortLabel $face } else { [string]$face.label }
        $total += (Get-PillWidth $label) + 2 * (S 2)
    }
    return $total
}

# Set a pill's normal face (icon glyph or text label) - used at build, disarm and toggle
function Set-PillFace($btn) {
    $b = $btn.Tag
    $glyph = if ($b.icon) { Get-IconGlyph ([string]$b.icon) } else { $null }
    # A side-bar button keeps the face Build-SideStrip gave it: its own square size and its own
    # fonts. Restored through the row's rules (after a confirm click, or a toggle), it took the
    # row's glyph font and width - invisible while the two sizes agreed, but with side bars
    # following display scaling the glyph shrank by a third after every confirm.
    $onSide = $false
    foreach ($ss in @($script:sideStrips)) { if ($ss -and $btn.Parent -eq $ss.Panel) { $onSide = $true; break } }
    if ($onSide) {
        if ($glyph) {
            $btn.Font = if ($script:iconFontSide) { $script:iconFontSide } else { $script:iconFontPanel }
            $btn.Text = $glyph
        } else {
            $btn.Font = if ($script:sideTextFont) { $script:sideTextFont } else { $script:btnFont }
            $lbl = [string]$(if ($b.short) { $b.short } else { $b.label })
            $btn.Text = if ($lbl.Length -gt 2) { $lbl.Substring(0, 2) } else { $lbl }
        }
        $btn.Width = $btn.Height
        return
    }
    if ($glyph) {
        $btn.Font = $script:iconFontPanel
        $btn.Text = $glyph
        $btn.Width = $pillH
    } else {
        $btn.Font = $script:btnFont
        $btn.Text = Get-DisplayLabel $b
        $btn.Width = Get-PillWidth $btn.Text
    }
}

function Read-ActiveSession {
    try {
        $item = Get-Item $activePath -ErrorAction SilentlyContinue
        if (-not $item) { return $false }
        if ($item.LastWriteTimeUtc -eq $script:activeTime) { return $false }
        $data = Get-Content $activePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:activeTime = $item.LastWriteTimeUtc
        try { $script:activeTs = [DateTime]::Parse([string]$data.ts).ToUniversalTime() } catch { $script:activeTs = $item.LastWriteTimeUtc }
        if ($data.session_id -and $data.session_id -ne $script:activeSession) {
            $script:activeSession = [string]$data.session_id
            return $true
        }
    } catch {}
    return $false
}

# ---------- UIA: read the displayed chat + chat-area geometry from the app's own UI ----------
$script:uiaTitle = $null      # title of the chat shown in the FIRST pane (primary strip)
$script:paneRect = $null      # first chat pane relative to the window
$script:rowCenterOff = $null  # bottom buttons' vertical center, measured from the pane bottom
$script:leftEdgeOff = $null   # right edge of the pane's left button cluster, from window left
$script:paneBottomOff = 0     # first pane's bottom edge, measured up from the window bottom
$script:paneBounds = @()      # measured pane rects, for side-bar margins
$script:panes = @()           # ALL chat panes (side-by-side / grid view) - one strip per pane
$script:uiaDirty = $false
$script:uiaLast = Get-Date '2000-01-01'
$script:uiaInterval = 1500    # ms between UIA passes; backs off once geometry is stable
$script:uiaStable = 0

# How much room sits beside each composer, for the vertical side bars.
#
# The composer path knows composer rects but not pane rects, and in a grid the usable margin is
# bounded by the NEIGHBOURING pane, not the window. So panes are grouped into rows by a coarse Y
# band (the same quantisation the strip ordering uses, because raw Y jitter reorders panes) and
# each one's boundary is the midpoint to its neighbour in that row. Single-column layouts fall
# through to the window edges, which is the same answer.
# The input BOX's edges for a pane: the measured row extents when present, else the composer's
# own. Room is measured from the box because that is what the side bars must clear - measuring
# from an Edit composer, which no longer spans the box, overstated the margin by the width of the
# in-box buttons and could let a bar claim room it then covered the box with.
function Get-PaneBoxL($p) { if ($null -ne $p.RowL) { return [double][Math]::Min([double]$p.RowL, [double]$p.Cx) }; return [double]$p.Cx }
function Get-PaneBoxR($p) { $cr = [double]$p.Cx + [double]$p.Cw; if ($null -ne $p.RowR) { return [double][Math]::Max([double]$p.RowR, $cr) }; return $cr }

function Set-PaneSideRooms($panes, $wr) {
    if (-not $panes -or $panes.Count -eq 0) { return }
    # A composer sits inside exactly one pane rect: use that pane's real edges when we have them.
    $measured = 0
    foreach ($p in $panes) {
        if (-not $p.Cx) { continue }
        $ccx = $p.Cx + $p.Cw / 2; $ccy = $p.Cy + $p.Ch / 2
        foreach ($pb in $script:paneBounds) {
            if ($ccx -ge $pb.X -and $ccx -le ($pb.X + $pb.W) -and $ccy -ge $pb.Y -and $ccy -le ($pb.Y + $pb.H)) {
                $p.PaneL = [int]$pb.X
                $p.PaneR = [int]($pb.X + $pb.W)
                $p.LeftRoom = [int]((Get-PaneBoxL $p) - $pb.X)
                $p.RightRoom = [int](($pb.X + $pb.W) - (Get-PaneBoxR $p))
                $p.BoundsReal = $true
                $measured++
                break
            }
        }
    }
    # One line for all panes: Write-CkLog dedupes against the LAST message only, so a single
    # unchanging summary is free while several alternating lines are not.
    Write-CkLog ("BOUNDS measured={0}/{1} rects={2} rooms={3}" -f $measured, $panes.Count, $script:paneBounds.Count,
        (($panes | ForEach-Object { "$($_.LeftRoom)/$($_.RightRoom)" }) -join ' '))
    Write-CkLog ("BOUNDS measured={0}/{1} rects={2} rooms={3}" -f $measured, $panes.Count, $script:paneBounds.Count,
        (($panes | ForEach-Object { "$($_.LeftRoom)/$($_.RightRoom)" }) -join ' '))
    if ($measured -eq $panes.Count) { return }

    # The boundary between two columns is the midpoint between their BOXES, not their composer
    # elements: an Edit composer no longer spans its box, and its right-hand in-box buttons are far
    # wider than its left-hand one, so a midpoint between Edits fell inside the left box and left a
    # bar negative room beside a box that had space.
    # Group by COLUMN, across every row. Grouping by row band handed a pane that happened to be
    # alone in its row the entire window as its margin, so its bars flew out to the window edge
    # while the pane directly below it - same column - got sane bounds. Columns are stable
    # regardless of how many rows happen to be populated.
    $cols = @()
    foreach ($p in $panes) {
        if (-not $p.Cx) { continue }
        $hit = $null
        foreach ($c in $cols) { if ([Math]::Abs($c.X - $p.Cx) -le 40) { $hit = $c; break } }
        if ($hit) {
            $hit.Panes += $p; if ($p.Cx -lt $hit.X) { $hit.X = $p.Cx }
            $bl = Get-PaneBoxL $p; $br = Get-PaneBoxR $p
            if ($bl -lt $hit.BL) { $hit.BL = $bl }; if ($br -gt $hit.BR) { $hit.BR = $br }
        }
        else { $cols += , @{ X = [double]$p.Cx; W = [double]$p.Cw; BL = (Get-PaneBoxL $p); BR = (Get-PaneBoxR $p); Panes = @($p) } }
    }
    $cols = @($cols | Sort-Object { $_.X })
    for ($i = 0; $i -lt $cols.Count; $i++) {
        $c = $cols[$i]
        $left = if ($i -eq 0) { [double]$wr.Left }
                else { $pv = $cols[$i - 1]; ($pv.BR + $c.BL) / 2 }
        $right = if ($i -eq ($cols.Count - 1)) { [double]$wr.Right }
                 else { $nx = $cols[$i + 1]; ($c.BR + $nx.BL) / 2 }
        foreach ($p in $c.Panes) {
            # A pane whose rect WAS measured keeps it. The fallback runs whenever any pane went
            # unmeasured, and used to overwrite the measured ones too - while leaving BoundsReal
            # set - so one neighbour missing from a read could hide or misclamp a bar beside a
            # perfectly measured edge (round 3 of 1.11.3). Inference is for the unmeasured only.
            if ($p.BoundsReal) { continue }
            $p.PaneL = [int]$left
            $p.PaneR = [int]$right
            $p.LeftRoom = [int]((Get-PaneBoxL $p) - $left)
            $p.RightRoom = [int]($right - (Get-PaneBoxR $p))
        }
    }
}

# Measure one chat pane: geometry, displayed chat title, bottom button row.
function Measure-Pane($pane, $wr) {
    $pr = $pane.Rect
    $paneBottom = $pr.Y + $pr.Height
    $info = @{
        OffL = [int]($pr.X - $wr.Left); OffT = [int]($pr.Y - $wr.Top); Width = [int]$pr.Width
        BottomOff = [int][Math]::Max(0, $wr.Bottom - $paneBottom)
        Title = $null; RowCenter = $null; LeftOff = $null
    }
    $btns = [CkUia]::FindCached($pane, [CkUia]::Button)
    # Chat title = leftmost named button in the pane's top strip
    $best = $null; $bestX = [double]::MaxValue
    foreach ($b in $btns) {
        $br = $b.Rect
        if ($br.Y -ge $pr.Y -and $br.Y -lt ($pr.Y + (SW $script:zoneTop)) -and $br.X -lt $bestX -and $b.Name) { $best = $b; $bestX = $br.X }
    }
    if ($best) { $info.Title = [string]$best.Name }
    # Bottom-left button cluster within THIS pane (grid panes have their own bottom bars)
    $sumY = 0.0; $n = 0; $rightEdge = $null
    foreach ($b in $btns) {
        $br = $b.Rect
        $cy = $br.Y + $br.Height / 2
        if ($cy -gt ($paneBottom - (SW $script:zoneBottom)) -and $cy -lt $paneBottom -and $br.X -ge $pr.X -and $br.X -lt ($pr.X + $pr.Width / 2)) {
            $sumY += $cy; $n++
            $re = $br.X + $br.Width
            if ($null -eq $rightEdge -or $re -gt $rightEdge) { $rightEdge = $re }
        }
    }
    if ($n -gt 0) {
        $info.RowCenter = [int]($paneBottom - ($sumY / $n))
        $info.LeftOff = [int]($rightEdge - $wr.Left)
    }
    return $info
}

# Turn ON Chromium's web accessibility tree (off by default until an AT client requests the
# render-widget root). Without this the whole web UI is a single opaque Document and we can
# see nothing inside. Continuous UIA polling in Update-UiaInfo keeps it from auto-disabling.
$script:a11yTarget = [IntPtr]::Zero
function Enable-WebA11y {
    if ($script:target -eq [IntPtr]::Zero -or $script:a11yTarget -eq $script:target) { return }
    try {
        foreach ($rw in [CkChild]::RenderWidgets($script:target)) {
            try { [CkUia]::Touch($rw) } catch {}
        }
        [CkUia]::Touch($script:target)
        $script:a11yTarget = $script:target
    } catch {}
}

# The chat composers: keyboard-focusable Groups named "Prompt", one per pane. Their positions
# ARE the pane layout (works for any split/grid), and each is the focus target for sending.
# Left edge of the composer's visible BOX, given the composer element and the button rects.
# The composer used to be a Group spanning the whole rounded input box. Since October 2026 it is
# an Edit spanning only the text line, which starts AFTER the "+" (Add) button inside the box.
# The control row below starts at the box edge, so a row search keyed to the Edit's own X
# rejected every row button, Anchored came out false, and every strip hid as if a dialog were
# open - measured: Edit X=1696, Add X=1640, row's "Bypass permissions" X=1643.
# So: a button whose centre lies on the composer's OWN line, just left of it, is inside the box,
# and the leftmost such button is the box edge.
#
# Review round 3 found the two ways that alone fails, and both are handled here:
# - It must not DEPEND on that button. If "+" is missing from one UIA read, or a narrow layout
#   drops it, the edge would fall back to the Edit's X and the strips would hide again. So an
#   Edit (any non-Group) composer with no measurable in-box button still searches $maxInset to
#   its left. A Group composer IS the box, so it keeps its own X - the old behaviour exactly,
#   which matters on older app builds where that wider search could reach the sidebar.
# - It must not reach into a NEIGHBOUR. $floor is the composer's own pane edge and the right edge
#   of any composer beside it on the same row (Get-ComposerFloor); nothing left of it counts.
function Get-RowSearchLeft($cx, $cy, $ch, $btnRects, $maxInset, $floor, [bool]$isGroup) {
    # FIRST, before any scan. Round 5: checking this only after the scan let an unrelated
    # same-line button left of a Group move its edge - so "unchanged" was not actually true.
    if ($isGroup) { return [double]$cx }
    $left = Get-InBoxLeft $cx $cy $ch $btnRects $maxInset $floor
    if ($null -ne $left) { return $left }
    $lo = [double]$cx - [double]$maxInset
    if ($null -ne $floor -and [double]$floor -gt $lo) { $lo = [double]$floor }
    return [double][Math]::Min([double]$cx, $lo)
}

# The MEASURED part of Get-RowSearchLeft: the leftmost button on the composer's own line, left of
# it, within $maxInset and never past $floor - or $null when there is none. Kept apart because a
# search window may be blind but a drawn position may not: the row strip and the left side bar are
# PLACED from this, and only ever from a button that is really there.
function Get-InBoxLeft($cx, $cy, $ch, $btnRects, $maxInset, $floor) {
    $lo = [double]$cx - [double]$maxInset
    if ($null -ne $floor -and [double]$floor -gt $lo) { $lo = [double]$floor }
    $left = $null
    foreach ($r in @($btnRects)) {
        if ($null -eq $r) { continue }
        $mid = [double]$r.Y + [double]$r.H / 2
        if ($mid -ge $cy -and $mid -le ($cy + $ch) -and [double]$r.X -lt $cx -and [double]$r.X -ge $lo) {
            if ($null -eq $left -or [double]$r.X -lt $left) { $left = [double]$r.X }
        }
    }
    return $left
}

function Get-RowCys($btnRects, $cBottom, $band, $boxL, $boxR, $slop, $floor, $ceil) {
    # The centre heights of every control on the row below the composer, across its whole BOX
    # ($boxL..$boxR, plus $slop) and never past this pane's $floor/$ceil. Review of 1.11.4: bounded
    # by the Edit's own span instead, the row's right end (Bypass ends at 2920, Usage at 2972, the
    # Edit at 2846) fell outside it, so one read missing Model left nothing and hid every strip
    # again; and without the floor/ceiling a tight split let a neighbour's control count as ours.
    $lo = [double]$boxL - [double]$slop
    if ($null -ne $floor -and [double]$floor -gt $lo) { $lo = [double]$floor }
    $hi = [double]$boxR + [double]$slop
    if ($null -ne $ceil -and [double]$ceil -lt $hi) { $hi = [double]$ceil }
    $cys = @()
    foreach ($r in @($btnRects)) {
        if ($null -eq $r) { continue }
        $mid = [double]$r.Y + [double]$r.H / 2
        if ($mid -gt [double]$cBottom -and $mid -lt ([double]$cBottom + [double]$band) -and
            [double]$r.X -ge $lo -and ([double]$r.X + [double]$r.W) -le $hi) { $cys += $mid }
    }
    return $cys
}

# Is the composer what is actually on top at ($x, $y), its own centre? UIA hit-test, then up the
# parents: the hit is usually the Edit itself or a text run inside it (measured: the Edit, depth
# 0). Anything else of Claude's - a menu or popover drawn over it - means it is covered. Other
# processes never count (see below), and a failed hit-test fails OPEN: hiding every strip on an
# exception is the outage this release fixes.
function Test-ComposerOnTop($el, $x, $y) {
    if ($null -eq $el) { return $true }
    try {
        $hit = [CkUia]::FromPoint([int]$x, [int]$y)
        if ($null -eq $hit) { return $true }
        # Only CLAUDE's own UI counts as covering it. Another app's window over the centre is left
        # to Test-PaneVisible, which probes each strip on its own: a strip that is still exposed
        # stays clickable (review round 2 of 1.11.4), and our own windows never count at all.
        if ([uint32]$hit.CurrentProcessId() -ne [uint32]$script:targetPid) { return $true }
        for ($i = 0; $null -ne $hit -and $i -lt 12; $i++) {
            if ([CkUia]::Same($hit, $el)) { return $true }
            $hit = $hit.Parent()
        }
        return $false
    } catch { return $true }
}

# Where a pane's row strip docks, and whether its control row was found at all (Anchored).
# The strip docks after the CONTIGUOUS left cluster of the row below the composer (Auto/+/mic/...):
# walk left to right and stop at the first real gap. The genuine controls sit ~6px apart, so a
# tight $gapTol keeps out anything further right (a send/stop control, the model label).
# November 2026 the app moved every control on that row to its RIGHT end and "+" up into the box,
# so the row's left half is empty. Measured: Edit 1685..2846, "+" 1621 on the Edit's line, and on
# the row below only Model 2515, Bypass permissions 2698 and Usage 2928. No cluster meant Anchored
# false, and every strip and side bar hid as if a dialog were open. So:
# - the cluster must START at the box's left edge (within $startTol). In a narrow split pane the
#   right-hand group reaches into the left 60% the caller scans, and taken as "the cluster" it
#   would dock the strip after the usage meter, at the far right of the box.
# - with no cluster, the row is still there if any control sits on it ($rowCys): dock at the box's
#   left edge, at that row's height. Only a row with no controls at all means a dialog is up -
#   the case Anchored exists for.
function Get-RowDock($rowBtns, $boxEdge, $rowCys, $cx, $cBottom, $gapTol, $startTol, $drop) {
    $rightEdge = [double]$cx; $sumY = 0.0; $n = 0
    foreach ($rb in (@($rowBtns) | Sort-Object X)) {
        if ($n -eq 0 -and [double]$rb.X -gt ([double]$boxEdge + [double]$startTol)) { break }
        if ($n -eq 0 -or [double]$rb.X -le ($rightEdge + [double]$gapTol)) {
            if ([double]$rb.R -gt $rightEdge) { $rightEdge = [double]$rb.R }
            $sumY += [double]$rb.CY; $n++
        } else { break }
    }
    if ($n -gt 0) { return @{ X = [int]$rightEdge; Y = [int]($sumY / $n); Anchored = $true } }
    $cys = @($rowCys | Where-Object { $null -ne $_ })
    if ($cys.Count -gt 0) {
        $s = 0.0; foreach ($cy in $cys) { $s += [double]$cy }
        return @{ X = [int]$boxEdge; Y = [int]($s / $cys.Count); Anchored = $true }
    }
    return @{ X = [int]$cx; Y = [int]([double]$cBottom + [double]$drop); Anchored = $false }
}

# The left side bar's anchor: the row below's leftmost control ($rowL), lowered to the box's
# in-box "+" ($inBoxL) when that lies further left. InBox says the anchor was REPLACED - then it
# sits inside the box, as the right bar's anchor (the mic) does, and Get-SideBarX must push the
# bar out by the same amount. Decided by the replacement itself, never by comparing X: a row
# control that merely shares the "+"'s X is outside the box and must not be nudged.
function Get-LeftAnchor($rowL, $inBoxL) {
    if ($null -ne $inBoxL -and ($null -eq $rowL -or [double]$inBoxL -lt [double]$rowL)) { return @{ X = $inBoxL; InBox = $true } }
    return @{ X = $rowL; InBox = $false }
}

# Screen X of a side bar of width $formW beside pane $pn. Each side anchors on the outermost
# measured control on its side: the left on RowL, the right on the composer's or the row's right
# edge, $edgeGap outside it, less $tuck.
# $nudge (sideNudge) pushes a bar further OUT, because an anchor INSIDE the chat's rounded box
# leaves the box's own padding between it and the box edge, and that edge is not in the
# accessibility tree. The right anchor (the mic) always lies inside, so it always takes it. The
# left anchor did not, while it came from the row below (real margin outside the box), and
# nudging it then pushed a correct bar away. Since November 2026 it is the in-box "+" instead
# (RowLInBox), which sits exactly as far inside the box as the mic does: without the nudge the
# left bar overlapped the box while the right one stood clear of it.
function Get-SideBarX([string]$side, $pn, [int]$formW, [int]$edgeGap, [int]$tuck, [int]$nudge) {
    if ($side -eq 'left') {
        $rowL = if ($null -ne $pn.RowL) { [int]$pn.RowL } else { [int]$pn.Cx }
        $x = [int]($rowL - $edgeGap - $formW + $tuck)
        if (-not $pn.RowLInBox) { return $x }
        $nx = $x - $nudge
        # The nudge never pushes the bar past the pane's left edge - but never pulls it further
        # in than it stood without the nudge either, so the room check (LeftRoom, measured from
        # the box to PaneL) still holds. Clamped by an INFERRED PaneL too, unlike the right
        # bar's clamp: the inferred edge is the midpoint to a neighbouring chat, and the nudge is
        # new - it must never carry a bar into the next pane.
        if ($null -ne $pn.PaneL) { $nx = [Math]::Max($nx, [Math]::Min($x, [int]$pn.PaneL + 2)) }
        return [int]$nx
    }
    $rowR = if ($null -ne $pn.RowR) { [int]$pn.RowR } else { [int]($pn.Cx + $pn.Cw) }
    $want = [int]([Math]::Max([int]($pn.Cx + $pn.Cw), $rowR) + $edgeGap - $tuck + $nudge)
    # Still clamped by the pane rect where that is real, so a bar is never drawn off the window.
    if ($pn.BoundsReal) { return [int][Math]::Min($want, [int]($pn.PaneR - $formW - 2)) }
    return $want
}

# Leftmost X the row search may use for composer $c: the left edge of the pane that contains it,
# raised to the right edge of any composer beside it on the SAME row (vertical spans overlap).
# Stacked panes do not overlap vertically, so they never limit each other. $null = no bound known.
# Right edge of the composer's visible BOX - the mirror of Get-RowSearchLeft, for the right-hand
# side bar. Measured 2026-10-20: the Edit now ends at x=2842 while Stop (2852..2903) and the mic
# (2917..2968) sit to its right INSIDE the box, so anchoring the right bar to the Edit's own edge
# put it on top of those buttons. (On 2026-10-14 the Edit still ran to the mic's right edge, which
# is why the right side looked fine then.) So: the rightmost button whose centre lies on the
# composer's own line, starting at or right of it, ending within $maxInset of it and never past
# $ceiling (this pane's right edge, or the next composer on the same row). A Group composer IS the
# box and returns its own right edge - old behaviour exactly, checked first.
# Unlike the left side there is no blind fallback: the left one only widens a SEARCH window, while
# here the result is where the bar is DRAWN, so without a measured button it stays on the
# composer's edge, as before.
function Get-RowSearchRight($cx, $cy, $cw, $ch, $btnRects, $maxInset, $ceiling, [bool]$isGroup) {
    $cr = [double]$cx + [double]$cw
    if ($isGroup) { return $cr }
    $hi = $cr + [double]$maxInset
    if ($null -ne $ceiling -and [double]$ceiling -lt $hi) { $hi = [double]$ceiling }
    $right = $cr
    foreach ($r in @($btnRects)) {
        if ($null -eq $r) { continue }
        $mid = [double]$r.Y + [double]$r.H / 2
        $rr = [double]$r.X + [double]$r.W
        if ($mid -ge $cy -and $mid -le ($cy + $ch) -and [double]$r.X -ge $cr -and $rr -le $hi) {
            if ($rr -gt $right) { $right = $rr }
        }
    }
    return $right
}

# Rightmost X the right-hand box search may use: the right edge of the pane containing the
# composer (both axes), lowered to the left edge of any composer beside it on the SAME row.
function Get-ComposerCeiling($c, $composers, $paneBounds, $btnRects) {
    $ceil = $null
    $midX = [double]$c.X + [double]$c.W / 2
    $midY = [double]$c.Y + [double]$c.H / 2
    foreach ($pb in @($paneBounds)) {
        if ($null -eq $pb) { continue }
        if ($midX -ge [double]$pb.X -and $midX -le ([double]$pb.X + [double]$pb.W) -and
            $midY -ge [double]$pb.Y -and $midY -le ([double]$pb.Y + [double]$pb.H)) {
            $pr = [double]$pb.X + [double]$pb.W
            if ($null -eq $ceil -or $pr -lt $ceil) { $ceil = $pr }
        }
    }
    $cRight = [double]$c.X + [double]$c.W
    $paneCeil = $ceil
    foreach ($o in @($composers)) {
        if ($null -eq $o -or [object]::ReferenceEquals($o, $c)) { continue }
        $overlap = ([double]$o.Y -lt ([double]$c.Y + [double]$c.H)) -and (([double]$o.Y + [double]$o.H) -gt [double]$c.Y)
        if ($overlap -and [double]$o.X -ge $cRight) {
            # A MEASURED pane edge lying between the two Edits IS the boundary. Inferring one from
            # buttons could only tighten it wrongly - round 2 of 1.11.3: one read missing Stop, or
            # boxes with no gutter, moved it into this box. Infer only when nothing measured does.
            if ($null -ne $paneCeil -and $paneCeil -ge $cRight -and $paneCeil -le [double]$o.X) { continue }
            # Not the neighbour's Edit edge: its in-box "+" sits LEFT of that edge, in the gap,
            # and would pass as this box's right edge (round-1 review of 1.11.3). The boundary is
            # the boundary between the two boxes (Get-BoxBoundary).
            $y0 = [Math]::Min([double]$o.Y, [double]$c.Y); $y1 = [Math]::Max([double]$o.Y + [double]$o.H, [double]$c.Y + [double]$c.H)
            $split = Get-BoxBoundary $cRight ([double]$o.X) $btnRects $y0 $y1
            if ($null -eq $ceil -or $split -lt $ceil) { $ceil = $split }
        }
    }
    return $ceil
}

# Lower X bound for the control-row filter: 12 px of tolerance left of the search edge, but never
# past the floor. Round 4: the tolerance alone crossed a hard floor, so a neighbour's control
# starting within 12 px left of it could anchor this pane's strip.
function Get-RowFilterLow($left, $floor) {
    $lowX = [double]$left - 12
    if ($null -ne $floor -and [double]$floor -gt $lowX) { $lowX = [double]$floor }
    return $lowX
}

# Where the boundary between two side-by-side composers' BOXES lies, between $fromX (the left
# composer's right edge) and $toX (the right composer's left edge). Each same-line button lying
# wholly in between belongs to the Edit its centre is NEARER to - Stop and mic hug the left Edit,
# "+" hugs the right one - and the boundary is midway between the last left-owned button and the
# first right-owned one. With none, the plain midpoint.
# Two rules were tried first and are wrong for this layout. The midpoint between the two EDITS
# falls inside the left box, because its right-hand buttons (Stop + mic, 126 px) are far wider
# than the right box's "+" (~35 px). The middle of the WIDEST gap broke as soon as one read missed
# a button: without Stop, the gap from the Edit to the mic became the widest (round 2 of 1.11.3).
# Nearest-Edit ownership survives a missing button, and holds even with no gutter at all: the
# mic's centre is ~100 px from its own Edit, and well over 100 px from the next one.
# Known limit: geometry alone cannot separate boxes whose buttons sit nearer the OTHER Edit.
# Used only where no measured pane edge separates the two (see Get-ComposerFloor/-Ceiling).
function Get-BoxBoundary($fromX, $toX, $btnRects, $y0, $y1) {
    $from = [double]$fromX; $to = [double]$toX
    $lmax = $from; $rmin = $to
    foreach ($r in @($btnRects)) {
        if ($null -eq $r) { continue }
        $mid = [double]$r.Y + [double]$r.H / 2
        $rx = [double]$r.X; $rr = $rx + [double]$r.W
        if ($mid -lt $y0 -or $mid -gt $y1 -or $rx -lt $from -or $rr -gt $to) { continue }
        $cx = ($rx + $rr) / 2
        if (($cx - $from) -le ($to - $cx)) { if ($rr -gt $lmax) { $lmax = $rr } }
        else { if ($rx -lt $rmin) { $rmin = $rx } }
    }
    if ($lmax -gt $rmin) { return ($from + $to) / 2 }   # contradictory read: nothing to trust
    return ($lmax + $rmin) / 2
}

function Get-ComposerFloor($c, $composers, $paneBounds, $btnRects) {
    $floor = $null
    # BOTH axes. Round 4: an X-only test let a pane from another ROW of a staggered 2x2 grid
    # supply the floor, which then rejected this pane's real row and hid its strip.
    $midX = [double]$c.X + [double]$c.W / 2
    $midY = [double]$c.Y + [double]$c.H / 2
    foreach ($pb in @($paneBounds)) {
        if ($null -eq $pb) { continue }
        if ($midX -ge [double]$pb.X -and $midX -le ([double]$pb.X + [double]$pb.W) -and
            $midY -ge [double]$pb.Y -and $midY -le ([double]$pb.Y + [double]$pb.H)) {
            if ($null -eq $floor -or [double]$pb.X -gt $floor) { $floor = [double]$pb.X }
        }
    }
    $paneFloor = $floor
    foreach ($o in @($composers)) {
        if ($null -eq $o -or [object]::ReferenceEquals($o, $c)) { continue }
        $overlap = ([double]$o.Y -lt ([double]$c.Y + [double]$c.H)) -and (([double]$o.Y + [double]$o.H) -gt [double]$c.Y)
        $oR = [double]$o.X + [double]$o.W
        if ($overlap -and $oR -le [double]$c.X) {
            # A MEASURED pane edge between the two Edits is the boundary (see Get-ComposerCeiling).
            if ($null -ne $paneFloor -and $paneFloor -ge $oR -and $paneFloor -le [double]$c.X) { continue }
            # Not the neighbour's Edit edge: since 2026-10-20 its Stop and mic sit right of that
            # edge, in the gap, where this composer's "+" search could take them. The box
            # boundary is the boundary between the two boxes (Get-BoxBoundary).
            $y0 = [Math]::Min([double]$o.Y, [double]$c.Y); $y1 = [Math]::Max([double]$o.Y + [double]$o.H, [double]$c.Y + [double]$c.H)
            $split = Get-BoxBoundary $oR ([double]$c.X) $btnRects $y0 $y1
            if ($null -eq $floor -or $split -gt $floor) { $floor = $split }
        }
    }
    return $floor
}

function Get-Composers($root) {
    $out = @()
    try {
        # Height ceiling scales with the window. The composer GROWS as you type or paste, and a
        # fixed 220px cap made a large pasted prompt stop matching - the pane dropped out and its
        # strip vanished until the text was sent. Anything taller than most of the window is a
        # container rather than an input, so cap at 60% of the window height.
        $maxH = 700
        try { $rb = $root.CurrentRect(); if ($rb.Height -gt 100) { $maxH = [int]($rb.Height * 0.6) } } catch {}
        # Query on the NAME alone and filter the control type below, instead of AND-ing a
        # ControlType condition into the query itself. Two reasons. The type is now configurable,
        # and OrCondition needs at least two conditions - a single configured type could not build
        # one. And a query that names the type is a query that returns nothing the day the app
        # changes it, which is exactly the failure this is fixing.
        # Each element comes back with its control type and rectangle already read, now.
        $els = [CkUia]::FindByName($root, $script:uiaComposerName)
        $rejectedTypes = @()
        foreach ($e in $els) {
            $ctPn = [string]$e.ControlType
            if (-not (Test-ComposerTypeAllowed $ctPn $script:uiaComposerTypes)) { $rejectedTypes += ($ctPn -replace '^ControlType\.', ''); continue }
            $b = $e.Rect
            # Height floor was 20. The Edit the app now exposes measured 34 here and 23 on a second
            # machine; at a lower monitor scale that 23 would fall under 20 and hide the strips
            # again, on someone else's desk, with the same silent symptom. Width >= 200 is the real
            # guard against decorative nodes, so the floor only has to exclude hairlines.
            if ($b.Width -lt 200 -or $b.Height -lt 12 -or $b.Height -gt $maxH) { continue }
            $out += [pscustomobject]@{ El = $e; X = [int]$b.X; Y = [int]$b.Y; W = [int]$b.Width; H = [int]$b.Height
                                       Type = ($ctPn -replace '^ControlType\.', '') }
        }
        # Say WHY nothing docked when the cause is knowable. The October 2026 outage logged
        # "measured=0" tens of thousands of times without a word about the cause, though the
        # composer was right there under its usual name, merely as a different control type.
        # Logged once per distinct type set, not every tick, so the log stays readable.
        if ($out.Count -eq 0 -and $rejectedTypes.Count -gt 0) {
            $seen = (@($rejectedTypes | Sort-Object -Unique) -join ',')
            # Marked as warned only once the line is confirmed written: a transient I/O failure
            # on the first attempt must not silence this diagnostic for the rest of the run.
            if ($script:composerTypeWarned -ne $seen) {
                $okLog = Write-CkLog ("COMPOSER '{0}' found as {1}, but uiaComposerType allows only {2} - add the type to uiaComposerType in buttons.json, or set it to '*'" -f `
                    $script:uiaComposerName, $seen, (@($script:uiaComposerTypes) -join ',')) -PassThru
                if ($okLog) { $script:composerTypeWarned = $seen }
            }
        }
    } catch {}
    return @($out)
}

function Update-UiaInfo {
    if (((Get-Date) - $script:uiaLast).TotalMilliseconds -lt $script:uiaInterval) { return }
    $script:uiaLast = Get-Date
    try {
        if ($script:target -eq [IntPtr]::Zero) { throw 'no window' }
        Enable-WebA11y   # turn the web AXTree on (idempotent per window); this poll keeps it alive
        $root = [CkUia]::FromHandle($script:target)
        $wr = New-Object CkWin+RECT
        [void][CkWin]::GetWindowRect($script:target, [ref]$wr)

        # Two signatures: CONTENT (which buttons each strip shows) vs GEOMETRY (where they sit).
        # Only a content change rebuilds buttons; geometry changes just reposition (no flicker).
        $prevContentSig = "$($script:panes.Count)|" + (($script:panes | ForEach-Object { $_.Title }) -join '|')
        $prevGeoSig = ($script:panes | ForEach-Object { "$($_.OffL),$($_.OffT),$($_.Width),$($_.RowCenter)" }) -join '|'

        # Strategy 0 (primary): the chat composers ("Prompt" groups) ARE the panes - one per
        # chat, in any split/grid layout. Their positions define where to dock each strip and
        # give us the exact element to focus when a button on that strip is clicked.
        # Sort into ROWS by a coarse Y band (so 1px render jitter between same-row panes can't
        # flip their order and swap strips), then left-to-right by X within each row.
        $composers = @(Get-Composers $root | Sort-Object @{ e = { [int]($_.Y / 50) } }, @{ e = { $_.X } })
        $newPanes = @()
        # Once composer detection has worked, losing it means the composers left the tree - a
        # Claude modal/menu is up. Do NOT fall back to legacy positioning then: that parks the
        # strips at the pane's left edge on top of the dialog. Hide them instead.
        if ($composers.Count -gt 0) { $script:composerSeen = $true; $script:composerLost = $false }
        elseif ($script:composerSeen) { $script:composerLost = $true }
        if ($composers.Count -gt 0) {
            # The panes' OWN rects, so a margin can be measured from the chat's real edge rather
            # than inferred. Composer elements stop well short of their pane, and midpoints
            # between neighbouring composers are not an edge at all.
            $script:paneBounds = @()
            foreach ($gp in [CkUia]::FindCached($root, [CkUia]::Group)) {
                $gn = $gp.Name
                if ($gn -and ($gn -match $script:uiaPaneMatch)) {
                    $gr = $gp.Rect
                    if ($gr.Width -gt (SW 250)) { $script:paneBounds += , @{ X = $gr.X; W = $gr.Width; Y = $gr.Y; H = $gr.Height } }
                }
            }
            # All buttons once (cached); per composer, find its control row (the Auto/+/mic bar
            # just below the input) so we dock the strip AFTER that left cluster, on that row -
            # exactly where it sat before, but per pane.
            $allBtns = [CkUia]::FindCached($root, [CkUia]::Button)
            $btnRects = @(foreach ($b in $allBtns) {
                $bb = $b.Rect
                @{ X = [double]$bb.X; Y = [double]$bb.Y; W = [double]$bb.Width; H = [double]$bb.Height }
            })
            foreach ($c in $composers) {
                $cBottom = $c.Y + $c.H
                # The row starts at the input BOX's edge, which for an Edit composer lies left of
                # the element itself - see Get-RowSearchLeft and Get-ComposerFloor.
                $cFloor = Get-ComposerFloor $c $composers $script:paneBounds $btnRects
                $boxL = Get-RowSearchLeft $c.X $c.Y $c.H $btnRects (SW 80) $cFloor ($c.Type -eq 'Group')
                $rowLo = Get-RowFilterLow $boxL $cFloor
                # Collect the control-row buttons just below this composer (its left half).
                $rowBtns = @()
                foreach ($b in $allBtns) {
                    $bb = $b.Rect
                    $bcy = $bb.Y + $bb.Height / 2
                    if ($bcy -gt $cBottom -and $bcy -lt ($cBottom + (SW 64)) -and $bb.X -ge $rowLo -and $bb.X -lt ($c.X + $c.W * 0.6)) {
                        $rowBtns += [pscustomobject]@{ X = [double]$bb.X; R = [double]($bb.X + $bb.Width); CY = $bcy }
                    }
                }
                # Drop wrapper nodes: a "button" whose rect fully contains a smaller one in the
                # same row is a grouping element, not a control. It shows up only in some reads,
                # and its far right edge was dragging the dock past the mic (random displacement).
                $rowBtns = @($rowBtns | Where-Object {
                    $a = $_
                    -not ($rowBtns | Where-Object { $_ -ne $a -and $_.X -ge $a.X -and $_.R -le $a.R -and (($_.R - $_.X) -lt ($a.R - $a.X)) })
                })
                # The row's OUTERMOST controls, for the side bars to sit just beyond. $rowBtns is
                # capped at the composer's left 60% to find the mic cluster, so it cannot give a
                # right extent. Bounded to this composer's own span: in a grid the neighbouring
                # panes' rows sit at the same Y and would otherwise be swept up.
                $rowL = $null; $rowEdges = @()
                foreach ($b in $allBtns) {
                    $bb = $b.Rect
                    $bcy = $bb.Y + $bb.Height / 2
                    if ($bcy -gt $cBottom -and $bcy -lt ($cBottom + (SW 64)) -and
                        $bb.X -ge ($c.X - (SW 40)) -and ($bb.X + $bb.Width) -le ($c.X + $c.W + (SW 40))) {
                        if ($null -eq $rowL -or $bb.X -lt $rowL) { $rowL = $bb.X }
                        $rowEdges += [double]($bb.X + $bb.Width)
                    }
                }
                # The COMPOSER's right edge, not any control on the row. Counting controls from
                # the outside in is unstable by construction: the row gains and loses a status
                # spinner as turns run, some of its items are text rather than buttons so they
                # never appear here at all, and every "outermost minus N" rule picked a
                # different element than the one it looked like on screen. The composer bounds
                # every one of them and does not move.
                # ...except that an Edit composer no longer IS the box: its in-box buttons (Stop,
                # mic) sit to its right on its OWN line - not on the unstable row below - so the
                # box edge is taken from those (Get-RowSearchRight), bounded to this pane.
                $cCeil = Get-ComposerCeiling $c $composers $script:paneBounds $btnRects
                $rowR = Get-RowSearchRight $c.X $c.Y $c.W $c.H $btnRects (SW 120) $cCeil ($c.Type -eq 'Group')
                # The box's MEASURED left edge: an in-box button on the composer's own line ("+"),
                # never the blind search window. $null for a Group (it IS the box) or when none
                # was read - then everything below behaves exactly as before.
                $inBoxL = if ($c.Type -eq 'Group') { $null } else { Get-InBoxLeft $c.X $c.Y $c.H $btnRects (SW 80) $cFloor }
                $boxEdge = if ($null -ne $inBoxL) { [double]$inBoxL } else { [double]$c.X }
                # Every control on the row, across the whole BOX and within this pane's bounds
                # (Get-RowCys) - not the Edit's own span, which since November 2026 stops short
                # of the box and of the usage meter at the row's right end.
                $rowCys = Get-RowCys $btnRects $cBottom (SW 64) $boxEdge $rowR (SW 40) $cFloor $cCeil
                $dock = Get-RowDock $rowBtns $boxEdge $rowCys $c.X $cBottom (SW 20) (SW 60) (SW 20)
                # Row controls prove the composer's row exists, not that nothing covers it: a Claude
                # menu or popover can leave the composer and the row in the tree while drawn over
                # them. So the composer must also be what is on top at its own centre.
                $anchored = $dock.Anchored -and (Test-ComposerOnTop $c.El ($c.X + $c.W / 2) ($c.Y + $c.H / 2))
                # The left side bar's anchor is the box's left edge too. It came from the row below
                # alone, which since November 2026 starts at the Model picker, far right - so the
                # bar fell back to the Edit's X and was drawn over "+".
                $leftAnchor = Get-LeftAnchor $rowL $inBoxL
                $rowL = $leftAnchor.X; $rowLInBox = $leftAnchor.InBox
                $dockX = $dock.X
                $dockY = $dock.Y
                $newPanes += @{
                    OffL = $c.X - $wr.Left; OffT = $c.Y - $wr.Top; Width = $c.W
                    BottomOff = 0; Title = $null; RowCenter = $null; LeftOff = $null
                    Cx = $c.X; Cy = $c.Y; Cw = $c.W; Ch = $c.H; Composer = $c.El
                    # Measured row extents; fall back to the composer's own edges.
                    RowL = if ($null -ne $rowL) { [int]$rowL } else { [int]$c.X }
                    RowLInBox = [bool]$rowLInBox
                    RowR = if ($null -ne $rowR) { [int]$rowR } else { [int]($c.X + $c.W) }
                    DockX = $dockX; DockY = $dockY
                    # Dock point stored RELATIVE to the composer, so the per-tick geometry
                    # refresh can recompute it live without redoing the expensive tree walk.
                    DockDX = $dockX - [int]$c.X
                    DockDY = $dockY - [int]($c.Y + $c.H)
                    # Did we find the control-row buttons we dock after? When a Claude modal
                    # (settings, connectors, a menu) is open they leave the tree, which both
                    # slides the strip to the pane's left edge and means the composer is not
                    # really usable - so the strip hides instead of floating over the dialog.
                    Anchored = $anchored
                }
            }
        } elseif ($script:composerSeen) {
            # Composers were there and vanished (modal/menu open): no panes -> every strip hides.
        } else {
            # Fallback (accessibility not yet built, or an unexpected layout): legacy pane groups.
            $allGroups = [CkUia]::FindCached($root, [CkUia]::Group)
            $found = @()
            foreach ($gp in $allGroups) {
                $gn = $gp.Name
                if ($gn -and ($gn -match $script:uiaPaneMatch) -and $gp.Rect.Width -gt (SW 250)) { $found += $gp }
            }
            if ($found.Count -gt 0) {
                foreach ($p in $found) { $newPanes += (Measure-Pane $p $wr) }
                $newPanes = @($newPanes | Sort-Object @{ e = { [int]($_.OffT / 100) } }, @{ e = { $_.OffL } })
            }
        }
        Set-PaneSideRooms $newPanes $wr
        $script:panes = $newPanes

        # Primary aliases = first pane (kept for the main strip and pinning)
        if ($newPanes.Count -gt 0) {
            $p0 = $newPanes[0]
            $script:paneRect = @{ OffL = $p0.OffL; Width = $p0.Width }
            $script:rowCenterOff = $p0.RowCenter
            $script:leftEdgeOff = $p0.LeftOff
            $script:paneBottomOff = $p0.BottomOff
            $script:paneComposer = $p0.Composer   # composer rect (screen px) for the primary strip
            if ($p0.Cx) { $script:paneCRect = @{ X = $p0.Cx; Y = $p0.Cy; W = $p0.Cw; H = $p0.Ch; DockX = $p0.DockX; DockY = $p0.DockY; Anchored = $p0.Anchored } } else { $script:paneCRect = $null }
            if ($p0.Title -ne $script:uiaTitle) { $script:uiaTitle = $p0.Title; $script:uiaDirty = $true }
        } else {
            $script:paneRect = $null; $script:rowCenterOff = $null; $script:leftEdgeOff = $null; $script:paneBottomOff = 0
            $script:paneComposer = $null; $script:paneCRect = $null
            if ($null -ne $script:uiaTitle) { $script:uiaTitle = $null; $script:uiaDirty = $true }
        }

        # Rebuild buttons ONLY when content changes (pane count or a pane's chat title).
        # Geometry drift (dragging, resizing) must NOT rebuild - the tick repositions instead.
        $newContentSig = "$($newPanes.Count)|" + (($newPanes | ForEach-Object { $_.Title }) -join '|')
        if ($newContentSig -ne $prevContentSig) { $script:uiaDirty = $true }

        # Back off polling once geometry is fully stable; any change resumes fast polling
        $newGeoSig = ($newPanes | ForEach-Object { "$($_.OffL),$($_.OffT),$($_.Width),$($_.RowCenter)" }) -join '|'
        if ($newGeoSig -eq $prevGeoSig -and $newContentSig -eq $prevContentSig) {
            if ($script:uiaStable -lt 6) { $script:uiaStable++ }
        } else { $script:uiaStable = 0 }
        $script:uiaInterval = if ($script:uiaStable -ge 6) { 5000 } else { 1500 }
    } catch {
        if ($null -ne $script:uiaTitle) { $script:uiaDirty = $true }
        $script:uiaTitle = $null
        $script:paneRect = $null
        $script:rowCenterOff = $null
        $script:leftEdgeOff = $null
        $script:paneBottomOff = 0
        $script:panes = @()
        $script:uiaInterval = 1500; $script:uiaStable = 0
    }
}

function Test-ChatButtonVisible($b) {
    if (-not $b.chat -and -not $b.chatTitle) { return $true }        # global
    if ($b.chatTitle -and $script:uiaTitle) {
        return ($b.chatTitle -eq $script:uiaTitle)                    # precise: the chat being displayed
    }
    if ($b.chat) {
        if ($script:activeExpired) { return $false }                  # fallback: last chat messaged
        return ($b.chat -eq $script:activeSession)
    }
    return $false
}

# ---------- Warm color palette (matches the app's dark theme) ----------
$colBar   = [System.Drawing.Color]::FromArgb(29, 29, 28)   # 1d1d1c - matches Claude's bottom bar
$colFill  = [System.Drawing.Color]::FromArgb(48, 47, 44)
$colHover = [System.Drawing.Color]::FromArgb(48, 48, 47)   # 30302f - matches Claude's own icon hover
$colDown  = [System.Drawing.Color]::FromArgb(58, 58, 56)   # a touch brighter for press feedback
$colText  = [System.Drawing.Color]::FromArgb(214, 210, 202)
$colIcon  = [System.Drawing.Color]::FromArgb(168, 168, 168)   # a8a8a8 - icon glyphs + kebab dots (soft grey, like Claude's own)
$colAccent = [System.Drawing.Color]::FromArgb(198, 146, 78)   # border on per-chat buttons (brightened for WCAG 1.4.11)
# ---- Group-flyout state cues ----
# The flyout surface is 46,45,43 (see FlyoutSurface.Surface), lighter than the bar, and the bar's
# hover fill measured 1.04:1 on it - invisible. These are computed against the FLYOUT's own
# surface instead. The ring carries the 3:1 (WCAG 1.4.11); the fill stays dark so the icon glyph
# (a8a8a8) on top of it keeps its 4.5:1. Measured against the flyout surface / with the glyph on
# the fill:
#   hover fill 56,55,52    1.16:1 surface   glyph on it 5.01:1
#   hover ring 134,131,124 3.64:1 surface
#   press fill 62,61,58    1.27:1 surface   glyph on it 4.57:1
#   press ring 196,191,181 7.51:1 surface
#   toggle ring 236,200,130 8.62:1 surface, 3.20:1 against ToggleFill
# The toggle ring reuses the on-state DOT colour deliberately: the toggled member then reads as
# one amber object, and the ON state stays non-user-colourable exactly as ToggleFill requires.
$colFlyHover = [System.Drawing.Color]::FromArgb(56, 55, 52)
$colFlyDown  = [System.Drawing.Color]::FromArgb(62, 61, 58)
$colFlyHoverRing = [System.Drawing.Color]::FromArgb(134, 131, 124)
$colFlyDownRing  = [System.Drawing.Color]::FromArgb(196, 191, 181)
$colFlyToggleRing = [System.Drawing.Color]::FromArgb(236, 200, 130)

# ---------- Per-KIND colors ----------
# Buttons are coloured by what they DO, not one at a time: prompts, slash commands, groups
# and toggles each get their own colour, so the bar reads as categories instead of confetti.
# Every swatch is light enough on the 1d1d1c bar to clear WCAG 1.4.11 (3:1 non-text).
#
# Each swatch is ALSO drawn as the text of its own menu row in the colour picker, which makes
# it 1.4.3 text (4.5:1) against BOTH menu row colours: the resting row (40,39,37) and the
# SELECTED row (62,60,56). The selected row is the binding one - you have to hover a row to
# click it, so the highlighted state is exactly when the label is being read. That constraint
# only became live when the renderer stopped overwriting these colours (see OnRenderItemText);
# until then every row rendered in the same grey and nothing here was measured on screen.
# red was 4.24:1 and blue 4.32:1 on the highlighted row and are brightened here to clear 4.5.
# Measured (normal row / highlighted row):
#   gray 6.28 / 4.63   blue 6.57 / 4.84   green 7.14 / 5.26
#   amber 6.60 / 4.86  red  6.42 / 4.73   purple 6.24 / 4.60
$script:ckPalette = [ordered]@{
    gray   = [System.Drawing.Color]::FromArgb(168, 168, 168)
    blue   = [System.Drawing.Color]::FromArgb(113, 176, 246)
    green  = [System.Drawing.Color]::FromArgb(123, 196, 127)
    amber  = [System.Drawing.Color]::FromArgb(217, 162,  95)
    red    = [System.Drawing.Color]::FromArgb(237, 146, 130)
    purple = [System.Drawing.Color]::FromArgb(183, 155, 224)
}
# Which colour slot a button draws from. Toggles are asked twice - off and on - because the
# whole point of a toggle is that its two states look different.
function Get-ColorKind($b) {
    if ($b.__isGroup) { return 'group' }
    if ($b.toggle) { return 'toggle' }
    if ([string]$b.text -match '^\s*/') { return 'command' }
    return 'text'
}
# $null means "no override": the button keeps the default grey it has always had, which is
# why text and commands look unchanged until someone actually picks a colour for them.
function Get-KindColor($b, [bool]$isOn) {
    $kind = Get-ColorKind $b
    # The ON state is deliberately NOT colourable: its white-on-amber is 4.67:1, and every
    # palette entry measures 1.8-2.2:1 on that fill. There is no choice here that is not a
    # regression, so the kind colour applies to the OFF state only.
    if ($isOn) { return $null }
    $name = $null
    try { $name = [string]$script:config.colors.$kind } catch {}
    if (-not $name) { return $null }
    if ($script:ckPalette.Contains($name)) { return $script:ckPalette[$name] }
    return $null
}
# The fore colour a button should actually draw with, kind override or the historic default.
function Get-ButtonFore($b, [bool]$isOn) {
    $c = Get-KindColor $b $isOn
    if ($c) { return $c }
    if ($b.icon) { return $colIcon }
    return $colText
}
# Square icon buttons, sized from the SAME setting the side strips use, so the menu's choice
# applies to the whole panel rather than to one bar. Not run through S(): the number is applied
# as pixels on every monitor, because a bar that changes size when the window moves between
# screens is the thing this setting exists to stop. The row therefore no longer tracks the app's
# own DPI scaling - a deliberate trade, and the reason the setting is a menu rather than a
# constant: on a scaled monitor, pick a larger number.
$pillH = S $script:btnLogical

# Strip background color (alias kept so the transparent-strip work has one knob).
$script:barColor = $colBar

# Recomposite a layered strip: paint its controls onto a transparent ARGB bitmap (button
# pixels at alpha=1 stay clickable but invisible) and push it to the window. A layered
# per-pixel-alpha window ignores normal WM_PAINT, so this replaces control painting.
function Update-LayeredStrip($frm, $pnl) {
    if (-not $frm -or -not $frm.IsHandleCreated) { return }
    $w = $frm.Width; $h = $frm.Height
    if ($w -le 0 -or $h -le 0) { return }
    $bmp = $null; $g = $null
    try {
        $bmp = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::FromArgb(0, 0, 0, 0))
        foreach ($ctrl in $pnl.Controls) {
            if ($ctrl -is [PillButton] -or $ctrl -is [GripHandle]) {
                $ctrl.RenderTo($g, ($pnl.Left + $ctrl.Left), ($pnl.Top + $ctrl.Top))
            }
        }
        [Layered]::Push($frm.Handle, $bmp, $frm.Left, $frm.Top)
    } catch { Write-CkLog "Update-LayeredStrip error: $($_.Exception.Message)" }
    finally { if ($g) { $g.Dispose() }; if ($bmp) { $bmp.Dispose() } }
}
# ---------- Group flyout ----------
$script:flyForm = $null      # the layered flyout window (one, reused)
$script:flySurface = $null   # the T-shaped background it draws
$script:flyOwner = $null     # the group button it is currently attached to
$script:flyLeftAt = $null
$script:flyPinned = $false   # opened by click: stays until dismissed, not just while hovered

function Hide-GroupFlyout {
    if ($script:flyForm -and $script:flyForm.Visible) { $script:flyForm.Hide() }
    $script:flyOwner = $null
    $script:flyPinned = $false
    # NOTE: $flyForm.Tag is deliberately NOT cleared here. A member click runs
    # Hide-GroupFlyout BEFORE Invoke-PillClick, and the Tag is what tells that click which
    # strip - and therefore which pane - it belongs to. Clearing it here would drop that
    # binding on every single send. Tag is cleared only when its owner is destroyed, below.
}

# A pinned flyout outlives the strip that opened it. When the pane count shrinks the owning
# strip form is hard-disposed (Close + Dispose in the tick), but nothing used to touch
# $flyForm.Tag or $flyPinned: the flyout stayed on screen with Tag pointing at a dead form,
# and clicking a member resolved to no pane at all. Tear the flyout down with its owner.
function Clear-FlyoutForForm($frm) {
    if (-not $frm -or -not $script:flyForm) { return }
    $same = $false
    try { $same = ($script:flyForm.Tag -eq $frm) } catch {}
    if (-not $same) { return }
    try { $script:flyForm.Tag = $null } catch {}
    Hide-GroupFlyout
}

# The strip form a click really belongs to. A button inside the group flyout lives in the
# flyout window, which is bound to no pane; $flyForm.Tag records the strip that opened it.
# BOTH the pane lookup and the geometric fallback must resolve through this - the redirect
# used to live inside Get-PaneForForm only, so on the fallback path the caller still measured
# the FLYOUT's rectangle and guessed a composer from the wrong coordinates.
# A missing or disposed Tag resolves to $null, so the caller fails closed rather than
# dereferencing a dead form or guessing.
function Resolve-StripForm($frm) {
    if (-not $frm) { return $null }
    if ($script:flyForm -and $frm -eq $script:flyForm) {
        $owner = $frm.Tag
        if (-not $owner) { return $null }
        try { if ($owner.IsDisposed) { return $null } } catch { return $null }
        return $owner
    }
    return $frm
}

# Compose the flyout the same way the strips are drawn: one ARGB bitmap pushed to a layered
# window. The T shape is painted first, then the member buttons on top of it.
function Update-FlyoutSurface {
    $frm = $script:flyForm
    if (-not $frm -or -not $frm.IsHandleCreated) { return }
    $w = $frm.Width; $h = $frm.Height
    if ($w -le 0 -or $h -le 0) { return }
    $bmp = $null; $g = $null
    try {
        $bmp = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::FromArgb(0, 0, 0, 0))
        $script:flySurface.RenderTo($g, 0, 0)
        foreach ($c in $frm.Controls) {
            if ($c -is [PillButton]) { $c.RenderTo($g, $c.Left, $c.Top) }
        }
        # The group button is a real child control now (see Show-GroupFlyout), so the loop
        # above already painted it in the same pass as the members.
        [Layered]::Push($frm.Handle, $bmp, $frm.Left, $frm.Top)
    } catch { Write-CkLog "Update-FlyoutSurface error: $($_.Exception.Message)" }
    finally { if ($g) { $g.Dispose() }; if ($bmp) { $bmp.Dispose() } }
}

# Open (or re-target) the flyout for a group button. $pin = opened by click, so it survives the
# cursor leaving until dismissed; hover-opened flyouts close on the tick's cursor check.
function Show-GroupFlyout($btn, [bool]$pin) {
    try {
        $tag = $btn.Tag
        if (-not $tag -or -not $tag.__isGroup) { return }
        $members = @($tag.members)
        if ($members.Count -eq 0) { return }
        if (-not $script:flyForm) {
            $script:flyForm = New-Object LayeredForm
            $script:flyForm.Text = 'Claude Buttons'
            $script:flyForm.TopMost = $true
            $script:flyForm.FormBorderStyle = 'None'
            $script:flyForm.ShowInTaskbar = $false
            $script:flyForm.StartPosition = 'Manual'
            $script:flySurface = New-Object FlyoutSurface
        }
        $frm = $script:flyForm
        foreach ($c in @($frm.Controls)) { $frm.Controls.Remove($c); $c.Dispose() }

        # Lay the member buttons out left to right inside the pill.
        $pad = S 5; $gap = S 4
        $mh = $pillH
        $mbs = @()
        foreach ($m in $members) {
            $mb = New-Object PillButton
            $mb.Tag = $m
            $mb.Height = $mh
            Set-PillFace $mb
            if ($m.toggle) { $mb.Toggled = (Get-ToggleState $m) }
            $mb.ForeColor = Get-ButtonFore $m $false
            $mb.Fill = if ($m.icon) { $script:barColor } else { $colFill }
            $mb.Bold = [bool]$m.icon
            $mb.Glyph = [bool]$m.icon
            # Flyout-specific state cues: the bar's hover fill is invisible on this surface.
            $mb.HoverFill = $colFlyHover
            $mb.DownFill = $colFlyDown
            $mb.HoverRing = $colFlyHoverRing
            $mb.DownRing = $colFlyDownRing
            $mb.ToggleRing = $colFlyToggleRing
            if ($m.chat) { $mb.Accent = $colAccent }
            $mb.AccessibleName = [string]$m.label
            $mb.ContextMenuStrip = $btnMenu
            $mb.add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $script:menuSource = $this } })
            $mb.add_Click({ $b = $this; Hide-GroupFlyout; Invoke-PillClick $b })
            # Hover tracking, so members get the same tooltip as buttons on the bar. Without
            # this the tip box only ever knew about strip buttons and the flyout was silent.
            $mb.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
            $mb.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
            $mb.add_Repaint({ Update-FlyoutSurface })
            $frm.Controls.Add($mb)
            $mbs += $mb
        }
        # A group on a vertical bar opens SIDEWAYS with its members stacked, mirroring the bar's
        # own orientation. Same T, rotated: the stem still points back at the group button, which
        # is what says which button the flyout belongs to when several sit stacked together.
        $vBar = Get-ButtonBar $tag
        if ($vBar -ne 'row') {
            # StemOnRight means the stem leaves the pill's RIGHT edge, i.e. the pill sits to the
            # LEFT of the button - which is what a RIGHT-hand bar needs so it opens inward over
            # the chat rather than outward off the edge of the window.
            $onRight = ($vBar -eq 'right')
            $stemH = $btn.Height + 2 * (S 3)
            $runH = 0
            foreach ($mb in $mbs) { $runH += $mb.Height }
            if ($mbs.Count -gt 1) { $runH += $gap * ($mbs.Count - 1) }
            $colW = 0
            foreach ($mb in $mbs) { if ($mb.Width -gt $colW) { $colW = $mb.Width } }
            $pillW2 = $colW + 2 * $pad
            $pillH3 = [Math]::Max($runH + 2 * $pad, $stemH)
            if ($pillH3 -le $stemH + (S 8)) { $pillH3 = $stemH }
            $stemLen = $btn.Width + (S 2)
            $totalW = $pillW2 + $stemLen
            $y = [int](($pillH3 - $runH) / 2)
            $colX = 0
            if (-not $onRight) { $colX = $stemLen }   # pill sits past the stem when it opens left
            foreach ($mb in $mbs) {
                $mb.Left = [int]($colX + ($pillW2 - $mb.Width) / 2)
                $mb.Top = $y
                $y += $mb.Height + $gap
            }
            $bScreen = $btn.PointToScreen([System.Drawing.Point]::new(0, 0))
            $stemY = [int](($pillH3 - $stemH) / 2)
            $top = [int]($bScreen.Y + $btn.Height / 2 - $pillH3 / 2)
            $left = if ($onRight) { [int]($bScreen.X - $totalW + $btn.Width + (S 1)) } else { [int]($bScreen.X - (S 1)) }
            # Keep the stem exactly centred on its button even if the column is clamped, the
            # same rule the horizontal flyout follows.
            $stemY = [Math]::Max(0, [Math]::Min($stemY, $pillH3 - $stemH))
            $script:flySurface.Vertical = $true
            $script:flySurface.StemOnRight = $onRight
            $script:flySurface.PillWidth = $pillW2
            $script:flySurface.StemY = $stemY
            $script:flySurface.StemHeight = $stemH
            $script:flySurface.Rad = [Math]::Max(4, [Math]::Floor($mh / 4))
            $script:flySurface.BottomPad = 0
            $script:flySurface.Width = $totalW
            $script:flySurface.Height = $pillH3
            $ob = New-Object PillButton
            $ob.Tag = $tag
            $ob.Width = $btn.Width; $ob.Height = $btn.Height
            Set-PillFace $ob
            $ob.Width = $btn.Width; $ob.Height = $btn.Height
            # The stem clone covers its side-bar button exactly, so it wears that button's face.
            # It is not attached to a side strip, so Set-PillFace gave it the ROW's font: with side
            # bars following display scaling the group icon shrank by a third on hover (review
            # round 3 of 1.11.4).
            $ob.Font = $btn.Font; $ob.Text = $btn.Text
            $ob.ForeColor = $btn.ForeColor; $ob.Fill = $btn.Fill; $ob.Bold = $btn.Bold; $ob.Glyph = $btn.Glyph
            # The group face sits INSIDE the flyout's stem, which is the same Surface colour as
            # the pill, so it needs the flyout's cues too - not the bar's.
            $ob.HoverFill = $colFlyHover; $ob.DownFill = $colFlyDown
            $ob.HoverRing = $colFlyHoverRing; $ob.DownRing = $colFlyDownRing
            $ob.AccessibleName = $btn.AccessibleName
            $ob.Left = $bScreen.X - $left
            $ob.Top = $bScreen.Y - $top
            $ob.ContextMenuStrip = $btnMenu
            $ob.add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $script:menuSource = $this } })
            $ob.add_Click({ Hide-GroupFlyout })
            $ob.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
            $ob.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
            $ob.add_Repaint({ Update-FlyoutSurface })
            $frm.Controls.Add($ob)
            $frm.Size = New-Object System.Drawing.Size($totalW, $pillH3)
            $frm.Location = New-Object System.Drawing.Point($left, $top)
            $frm.Tag = $btn.FindForm()
            $script:flyOwner = $btn
            $script:flyPinned = $pin
            if (-not $frm.Visible) { $frm.Show() }
            Update-FlyoutSurface
            return
        }
        $script:flySurface.Vertical = $false
        $stemW = $btn.Width + 2 * (S 3)
        $runW = 0
        foreach ($mb in $mbs) { $runW += $mb.Width }
        if ($mbs.Count -gt 1) { $runW += $gap * ($mbs.Count - 1) }
        $pillW = [Math]::Max($runW + 2 * $pad, $stemW)
        # A single member (or anything barely wider than the stem) should read as one seamless
        # rectangle, not a blob with a step where pill meets stem - so snap the widths equal.
        if ($pillW -le $stemW + (S 8)) { $pillW = $stemW }
        # Centre the run in the FINAL width. Laying out from a fixed left pad left the icon a
        # couple of px right of centre once the pill snapped to the (narrower) stem width.
        $x = [int](($pillW - $runW) / 2)
        foreach ($mb in $mbs) { $mb.Left = $x; $mb.Top = $pad; $x += $mb.Width + $gap }
        $pillH2 = $mh + 2 * $pad

        # Geometry: pill centred over the group button where possible, clamped to the pane so it
        # never hangs off the edge. The stem marks where the group button sits underneath.
        $bScreen = $btn.PointToScreen([System.Drawing.Point]::new(0, 0))
        $desiredLeft = $bScreen.X + [int]($btn.Width / 2) - [int]($pillW / 2)
        $left = $desiredLeft
        # Clamp to the pane this button actually belongs to. Using the primary pane's rect put
        # every other column's flyout inside that one pane instead of over its own group button.
        $ownPane = Get-PaneForForm $btn.FindForm()
        if ($ownPane -and $ownPane.Cx) {
            $minL = [int]$ownPane.Cx + (S 4)
            $maxL = [int]($ownPane.Cx + $ownPane.Cw) - $pillW - (S 4)
            if ($maxL -lt $minL) { $maxL = $minL }
            $left = [Math]::Max($minL, [Math]::Min($desiredLeft, $maxL))
        }
        $stemLeft = $bScreen.X - (S 3) - $left
        # The stem has to stay EXACTLY centred on the group button, or the button reads as
        # off-centre inside its own stem (its highlight sits nearer one wall than the other).
        # Sliding the stem to keep it inside the pill was the wrong knob: it silently broke
        # that centring near a pane edge. Move the PILL instead, so the T stays true and only
        # the pane-edge margin gives.
        $stemMax = $pillW - $stemW
        if ($stemLeft -lt 0) { $left += $stemLeft; $stemLeft = 0 }
        elseif ($stemLeft -gt $stemMax) { $left += $stemLeft - $stemMax; $stemLeft = $stemMax }
        $gapY = S 2
        $top = $bScreen.Y - $pillH2 - $gapY
        $botPad = S 2
        $height = $pillH2 + $gapY + $btn.Height + $botPad

        # Same formula PillButton uses for its hover highlight, so the flyout's corners and the
        # corners of the buttons sitting in it are the same shape.
        # Floor, not [int]: PowerShell's [int] ROUNDS (27/4 -> 7) while C#'s int division
        # truncates (-> 6). Rounding here would set the flyout a pixel rounder than the very
        # buttons it is matching.
        $script:flySurface.Rad = [Math]::Max(4, [Math]::Floor($mh / 4))
        $script:flySurface.PillHeight = $pillH2
        $script:flySurface.StemTop = $pillH2 + $gapY
        $script:flySurface.StemLeft = $stemLeft
        $script:flySurface.StemWidth = $stemW
        $script:flySurface.BottomPad = $botPad
        $script:flySurface.Width = $pillW
        $script:flySurface.Height = $height

        # The group button itself, as a REAL control inside the flyout rather than a picture
        # painted onto it. The flyout covers the strip, so a drawn-only button swallowed every
        # right-click, hover and tooltip aimed at it - it looked interactive and was not.
        # Positioned from the strip button's own screen point, so it stays pixel-identical.
        $ob = New-Object PillButton
        $ob.Tag = $tag
        $ob.Width = $btn.Width; $ob.Height = $btn.Height
        Set-PillFace $ob
        $ob.ForeColor = $btn.ForeColor
        $ob.Fill = $btn.Fill
        $ob.Bold = $btn.Bold
        $ob.Glyph = $btn.Glyph
        # Same surface as the members (the stem is filled with FlyoutSurface.Surface), so the
        # same flyout-specific cues rather than the bar's.
        $ob.HoverFill = $colFlyHover
        $ob.DownFill = $colFlyDown
        $ob.HoverRing = $colFlyHoverRing
        $ob.DownRing = $colFlyDownRing
        $ob.AccessibleName = $btn.AccessibleName
        $ob.Left = $bScreen.X - $left
        $ob.Top  = $bScreen.Y - $top
        $ob.ContextMenuStrip = $btnMenu
        $ob.add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $script:menuSource = $this } })
        $ob.add_Click({ Hide-GroupFlyout })   # clicking the open group closes it
        $ob.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
        $ob.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
        $ob.add_Repaint({ Update-FlyoutSurface })
        $frm.Controls.Add($ob)

        $frm.Size = New-Object System.Drawing.Size($pillW, $height)
        $frm.Location = New-Object System.Drawing.Point($left, $top)
        $frm.Tag = $btn.FindForm()   # owning strip, so member clicks resolve to the right pane
        # (A geometry trace used to be logged here. Show-GroupFlyout is bound to MouseEnter on
        # every group button, and the line embedded changing screen coordinates, so Write-CkLog's
        # identical-message dedupe never caught it: the log grew with mouse movement alone.)
        $script:flyOwner = $btn
        $script:flyPinned = $pin
        if (-not $frm.Visible) { $frm.Show() }
        Update-FlyoutSurface
    } catch { Write-CkLog "Show-GroupFlyout error: $($_.Exception.Message)" }
}

# Re-push the strip that owns a control (fired from a button's Repaint event on hover/toggle).
function Render-StripFor($ctrl) {
    if (-not $ctrl) { return }
    $pnl = $ctrl.Parent
    if ($pnl) { Update-LayeredStrip $pnl.FindForm() $pnl }
}

# ---------- UI ----------
$form = New-Object LayeredForm
$form.Text = 'Claude Buttons'
$form.TopMost = $true
# TopMost + the occlusion probe below. Do NOT try to attach these to Claude's owner chain
# (GWLP_HWNDPARENT): it hung claude.exe (Windows "stopped communicating", event 1002) because
# this UI thread blocks on synchronous UIA/SendKeys work, and the window manager then waits on
# it for the owner chain's z-order/activation. Verified by crash log, not theory.
$form.FormBorderStyle = 'None'
$form.ShowInTaskbar = $false
$form.AutoSize = $true
$form.AutoSizeMode = 'GrowAndShrink'
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point(-4000, -4000)
# Layered forms draw via UpdateLayeredWindow (see Update-LayeredStrip); no Opacity/BackColor.

$panel = New-Object System.Windows.Forms.FlowLayoutPanel
$panel.FlowDirection = 'LeftToRight'
$panel.WrapContents = $false
$panel.AutoSize = $true
$panel.AutoSizeMode = 'GrowAndShrink'
$panel.Padding = New-Object System.Windows.Forms.Padding(0, (S(2)), (S(3)), (S(2)))
[System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($panel, $true, $null)
$form.Controls.Add($panel)

# Dark theme on all menus (applies to the whole process)
[System.Windows.Forms.ToolStripManager]::Renderer = New-Object CkRenderer

# Custom hover tooltip - the built-in WinForms ToolTip is unreliable on a
# window that never takes focus, so we draw our own themed tip form.
$tipForm = New-Object NoActivateForm
$tipForm.FormBorderStyle = 'None'
$tipForm.TopMost = $true
$tipForm.ShowInTaskbar = $false
$tipForm.StartPosition = 'Manual'
$tipForm.AutoSize = $true
$tipForm.AutoSizeMode = 'GrowAndShrink'
$tipForm.BackColor = [System.Drawing.Color]::FromArgb(46, 45, 43)
$tipForm.Padding = New-Object System.Windows.Forms.Padding((S 9), (S 6), (S 9), (S 6))
$tipLbl = New-Object System.Windows.Forms.Label
$tipLbl.AutoSize = $true
$tipLbl.MaximumSize = New-Object System.Drawing.Size((S 360), 0)
$tipLbl.Font = New-Object System.Drawing.Font('Segoe UI', 8.25)
$tipLbl.ForeColor = [System.Drawing.Color]::FromArgb(216, 212, 204)
$tipLbl.BackColor = $tipForm.BackColor
$tipLbl.Location = New-Object System.Drawing.Point((S 9), (S 6))
$tipForm.Controls.Add($tipLbl)

$script:hoverCtrl = $null
$script:hoverAt = Get-Date '2000-01-01'
$script:balloonShown = $false
$script:tipUntil = $null

function Show-TipForm([string]$text, $anchorCtrl) {
    try {
        $tipLbl.Text = $text
        $p = $anchorCtrl.PointToScreen([System.Drawing.Point]::Empty)
        $af = $anchorCtrl.FindForm()
        if (-not $af) { $af = $form }
        $x = $p.X
        $y = $af.Top - $tipForm.Height - (S 7)   # above the strip the control sits in
        if ($y -lt 0) { $y = $af.Bottom + (S 7) }
        $tipForm.Location = New-Object System.Drawing.Point($x, $y)
        if (-not $tipForm.Visible) { $tipForm.Show() }
    } catch {}
}

# A send was abandoned - say so where the user is already looking. Every other failure in this
# path only ever reached the log file, which means "I clicked and nothing happened" was
# indistinguishable from success. Reuses the tooltip window so nothing takes focus.
function Show-SendWarning([string]$text) {
    try {
        $anchor = if ($script:lastClickedBtn) { $script:lastClickedBtn } else { $grip }
        # Reuse $script:tipUntil: the tick checks it BEFORE the hover branch, so the warning
        # stays put for its full duration instead of being replaced the moment the pointer
        # moves - and the existing timeout logic hides it, with no second mechanism to keep
        # in sync.
        $script:tipUntil = (Get-Date).AddSeconds(8)
        Show-TipForm $text $anchor
    } catch {}
}

# Hover-tekst for en knap: valgfri "desc"-forklaring + kommando + scope + betjening
function Get-TipText($b) {
    # A group stands for a set, not a prompt: there is no text to preview and none of the
    # send/insert wording applies.
    if ($b.__isGroup) {
        return "$($b.label)`n$((L 'tipGroup') -f @($b.members).Count)`n$(L 'tipGroupHint')"
    }
    $head = if ($b.icon) { "$($b.label): $($b.text)" } else { [string]$b.text }
    $head = $head -replace "`r`n", ' ' -replace "`n", ' '
    if ($head.Length -gt 140) { $head = $head.Substring(0, 140) + [char]0x2026 }
    $scope = if ($b.chat -or $b.chatTitle) {
        $sl = if ($b.chatTitle) { $b.chatTitle } elseif ($b.chatLabel) { $b.chatLabel } else { $null }
        if ($sl) { (L 'tipChatIn') -f $sl } else { L 'tipChatOnly' }
    } else { L 'tipGlobal' }
    $enter = if ($b.toggle) { L 'tipToggle' } elseif ($b.submit -and -not $b.chat) { L 'tipSends' } else { L 'tipInserts' }
    $out = ''
    if ($b.desc) { $out = "$($b.desc)`n" }
    # Only advertise Shift-click on buttons that would otherwise send.
    $shiftHint = if ($b.submit -and -not $b.chat) { "`n$(L 'tipShift')" } else { '' }
    "$out$head`n$scope - $enter$shiftHint`n$(L 'tipRemove')"
}

# Grip
$grip = New-Object GripHandle
$grip.BackColor = $script:barColor
$grip.DotColor = $colIcon
$grip.HoverFill = $colHover
$grip.DownFill = $colDown
$grip.Width = $pillH
$grip.Height = $pillH
$grip.Margin = New-Object System.Windows.Forms.Padding((S(3)))
$grip.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
$grip.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
$grip.add_Repaint({ Render-StripFor $this })

# ---------- Instant pin menu (no Claude involved) ----------
function Get-PinCatalog {
    $cat = if ($script:lang -eq 'da') { @(
        @{ text = '/code-review'; label = 'Code review'; short = 'Review' },
        @{ text = '/simplify'; label = 'Forenkl koden'; short = 'Forenkl' },
        @{ text = '/verify'; label = 'Verificér ændring'; short = 'Verify' },
        @{ text = 'fortsæt'; label = 'Fortsæt'; short = 'Fortsæt' }
    ) } else { @(
        @{ text = '/code-review'; label = 'Code review'; short = 'Review' },
        @{ text = '/simplify'; label = 'Simplify code'; short = 'Simplify' },
        @{ text = '/verify'; label = 'Verify change'; short = 'Verify' },
        @{ text = 'continue'; label = 'Continue'; short = 'Cont.' }
    ) }
    # Claude Code's own built-in commands. These are compiled into Claude Code, not files on
    # disk, so unlike skills they cannot be discovered and have to be listed. Only commands that
    # actually DO something when typed into the composer are here: /config, /model, /mcp,
    # /doctor, /memory, /resume and friends open an interactive terminal panel, so pinning them
    # would create a button that silently does nothing in the desktop app.
    $cat += if ($script:lang -eq 'da') { @(
        @{ text = '/compact'; label = 'Komprimér samtale'; short = 'Kompakt' },
        @{ text = '/context'; label = 'Kontekstforbrug'; short = 'Kontekst' },
        @{ text = '/usage'; label = 'Forbrug og pris'; short = 'Forbrug' },
        @{ text = '/status'; label = 'Sessionsstatus'; short = 'Status' },
        @{ text = '/export'; label = 'Eksportér samtale'; short = 'Eksport' },
        @{ text = '/help'; label = 'Hjælp'; short = 'Hjælp' },
        @{ text = '/clear'; label = 'Ny samtale (rydder)'; short = 'Ryd'; confirm = $true }
    ) } else { @(
        @{ text = '/compact'; label = 'Compact conversation'; short = 'Compact' },
        @{ text = '/context'; label = 'Context usage'; short = 'Context' },
        @{ text = '/usage'; label = 'Usage and cost'; short = 'Usage' },
        @{ text = '/status'; label = 'Session status'; short = 'Status' },
        @{ text = '/export'; label = 'Export conversation'; short = 'Export' },
        @{ text = '/help'; label = 'Help'; short = 'Help' },
        # Discards the conversation, so it gets the same two-click confirm as shutdown/delete.
        @{ text = '/clear'; label = 'New conversation (clears)'; short = 'Clear'; confirm = $true }
    ) }
    $known = @($cat | ForEach-Object { $_.text })
    # Your own skills under ~/.claude/skills appear in the menu automatically
    try {
        Get-ChildItem (Join-Path $env:USERPROFILE '.claude\skills') -Directory -ErrorAction Stop | ForEach-Object {
            $t = "/$($_.Name)"
            $confirm = ($_.Name -match 'close-pc|shutdown|delete|deploy')
            if ($known -notcontains $t) { $cat += @{ text = $t; label = $_.Name; short = $null; confirm = $confirm } }
        }
    } catch {}
    return $cat
}

function Add-PinnedButton($entry, [bool]$global) {
    try {
        $chatId = ''
        if (-not $global) {
            if ($script:uiaTitle) {
                if ($script:activeSession -and -not $script:activeExpired) { $chatId = $script:activeSession }
            } elseif ($script:activeSession -and -not $script:activeExpired) {
                $chatId = $script:activeSession
            } else {
                [void][System.Windows.Forms.MessageBox]::Show((L 'noActive'), 'Claude Buttons', 'OK', 'Warning')
                return
            }
        }
        foreach ($b in $script:config.buttons) {
            if ($b.text -eq $entry.text -and ([string]$b.chat -eq $chatId)) {
                [void][System.Windows.Forms.MessageBox]::Show((L 'dupPin'), 'Claude Buttons', 'OK', 'Information')
                return
            }
        }
        Write-CkLog "Pinning button: label='$($entry.label)' global=$global chatScoped=$([bool]$chatId)"
        $new = [ordered]@{ label = [string]$entry.label; text = [string]$entry.text; submit = $true }
        if ($entry.short) { $new.short = [string]$entry.short }
        if ($entry.confirm) { $new.confirm = $true }
        if ($chatId) { $new.chat = $chatId }
        if (-not $global -and $script:uiaTitle) { $new.chatTitle = $script:uiaTitle }  # bind to the DISPLAYED chat
        $newObj = [pscustomobject]$new
        if (Update-Buttons { param($btns) @($btns) + $newObj }) { Rebuild-Buttons }
    } catch { Write-CkLog "Add-PinnedButton error: $($_.Exception.Message)" }
}

function Set-CkLang([string]$l) {
    try { $script:lang = $l; Save-PanelState; Rebuild-Buttons } catch { Write-CkLog "Set-CkLang error: $($_.Exception.Message)" }
}

$gripMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miPin = New-Object System.Windows.Forms.ToolStripMenuItem 'Pin new button'
[void]$gripMenu.Items.Add($miPin)
$miLang = New-Object System.Windows.Forms.ToolStripMenuItem 'Language'
$subEn = New-Object System.Windows.Forms.ToolStripMenuItem 'English'
$subEn.add_Click({ Set-CkLang 'en' })
$subDa = New-Object System.Windows.Forms.ToolStripMenuItem 'Dansk'
$subDa.add_Click({ Set-CkLang 'da' })
[void]$miLang.DropDownItems.Add($subEn)
[void]$miLang.DropDownItems.Add($subDa)
[void]$gripMenu.Items.Add($miLang)
# Colours, one submenu per kind. Nested submenus are native here (unlike the bar flyout,
# which stays one level deep on purpose) - the kebab is a real menu, so a menu inside a menu
# behaves the way every other Windows menu does.
$miColors = New-Object System.Windows.Forms.ToolStripMenuItem 'Colours'
[void]$gripMenu.Items.Add($miColors)
$miKebabBar = New-Object System.Windows.Forms.ToolStripMenuItem 'Move to bar'
[void]$gripMenu.Items.Add($miKebabBar)
# Side-bar button size, picked from the menu rather than guessed in code. How large this should
# be turned out to be pure taste, and four rounds of choosing a number here - 40, 27, 22, 21 -
# each needed a rebuild, a reinstall and a look before anyone could say whether it was right.
# A menu makes that one click, and the answer lands in buttons.json where it survives updates.
$miSideSize = New-Object System.Windows.Forms.ToolStripMenuItem 'Side bar size'
[void]$gripMenu.Items.Add($miSideSize)
$script:ckSideSizes = @(14, 16, 18, 21, 24, 27, 32, 40, 48, 56, 64)

function Set-SideBtnSize([int]$px) {
    $ok = Update-Config {
        param($cfg)
        $cfg | Add-Member -NotePropertyName btnSize -NotePropertyValue $px -Force
        $cfg
    }
    if ($ok) {
        $script:btnLogical = $px
        $script:pillH = S $px     # the row is sized from this too now, via S() like everything
                                  # else that has to line up with the app's own controls
        Update-PanelIconFont      # the glyph is sized from this too, or the box moves alone
        Hide-GroupFlyout
        Rebuild-Buttons
    }
}

function Set-SideFollowScale([bool]$on) {
    $ok = Update-Config {
        param($cfg)
        if ($on) { $cfg | Add-Member -NotePropertyName sideFollowScale -NotePropertyValue $true -Force }
        else { $cfg.PSObject.Properties.Remove('sideFollowScale') }
        $cfg
    }
    if ($ok) {
        $script:sideFollowScale = $on
        Update-PanelIconFont
        Hide-GroupFlyout
        Rebuild-Buttons
    }
}

function Fill-SideSizeMenu {
    $miSideSize.DropDownItems.Clear()
    foreach ($px in $script:ckSideSizes) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem ("$px px")
        $mi.Tag = $px
        $mi.Checked = ($px -eq $script:btnLogical)
        $mi.add_Click({ Set-SideBtnSize ([int]$this.Tag) })
        [void]$miSideSize.DropDownItems.Add($mi)
    }
    [void]$miSideSize.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $mf = New-Object System.Windows.Forms.ToolStripMenuItem (L 'followScale')
    $mf.Checked = $script:sideFollowScale
    $mf.add_Click({ Set-SideFollowScale (-not $script:sideFollowScale) })
    [void]$miSideSize.DropDownItems.Add($mf)
}

# Moves the kebab AND every button with it, because "move the bar" is what the menu says and
# what people mean. It used to move the kebab alone, leaving the buttons behind on the old bar -
# so the strip appeared to split in two and the only way to reunite it was to move each button
# by hand through its own context menu.
function Set-KebabBar([string]$bar) {
    $ok = Update-Config {
        param($cfg)
        if ($bar -eq 'row') { $cfg.PSObject.Properties.Remove('kebabBar') }
        else { $cfg | Add-Member -NotePropertyName kebabBar -NotePropertyValue $bar -Force }
        # Take the buttons along. Written inside the SAME transform as the kebab move, so the two
        # cannot land separately: one lock, one atomic write, and a failure leaves both where
        # they were rather than splitting the strip across two bars.
        $cfg.buttons = @(@($cfg.buttons) | ForEach-Object {
            if ($null -eq $_) { return }
            if ($bar -eq 'row') { $_.PSObject.Properties.Remove('bar') }
            else { $_ | Add-Member -NotePropertyName bar -NotePropertyValue $bar -Force }
            $_
        })
        $cfg
    }
    if ($ok) { $script:kebabBar = $bar; Hide-GroupFlyout; Rebuild-Buttons }
}

function Fill-KebabBarMenu {
    $miKebabBar.DropDownItems.Clear()
    foreach ($bar in $script:ckBars) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem (L "bar_$bar")
        $mi.Tag = $bar
        $mi.Checked = ($bar -eq $script:kebabBar)
        $mi.add_Click({ Set-KebabBar ([string]$this.Tag) })
        [void]$miKebabBar.DropDownItems.Add($mi)
    }
}
$script:ckKinds = @('text', 'command', 'group', 'toggle')
$script:miKind = @{}
foreach ($k in $script:ckKinds) {
    $mi = New-Object System.Windows.Forms.ToolStripMenuItem $k
    $script:miKind[$k] = $mi
    [void]$miColors.DropDownItems.Add($mi)
}

function Set-KindColor([string]$kind, [string]$name) {
    $ok = Update-Config {
        param($cfg)
        if (-not $cfg.PSObject.Properties['colors'] -or -not $cfg.colors) {
            $cfg | Add-Member -NotePropertyName colors -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        if ($name) { $cfg.colors | Add-Member -NotePropertyName $kind -NotePropertyValue $name -Force }
        else { $cfg.colors.PSObject.Properties.Remove($kind) }
        $cfg
    }
    if ($ok) { Hide-GroupFlyout; Rebuild-Buttons }
}

# One palette submenu for a kind, current pick ticked. Each swatch is drawn IN its own colour
# rather than named, so the list shows what it will look like.
function Fill-ColorMenu($sub, [string]$kind) {
    $sub.DropDownItems.Clear()
    $cur = ''
    try { $cur = [string]$script:config.colors.$kind } catch {}
    $def = New-Object System.Windows.Forms.ToolStripMenuItem (L 'colDefault')
    $def.Tag = @{ kind = $kind; name = '' }
    $def.Checked = -not $cur
    $def.add_Click({ $t = $this.Tag; Set-KindColor $t.kind $t.name })
    [void]$sub.DropDownItems.Add($def)
    [void]$sub.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    foreach ($n in $script:ckPalette.Keys) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem (L "col_$n")
        $mi.ForeColor = $script:ckPalette[$n]
        $mi.Tag = @{ kind = $kind; name = $n }
        $mi.Checked = ($n -eq $cur)
        $mi.add_Click({ $t = $this.Tag; Set-KindColor $t.kind $t.name })
        [void]$sub.DropDownItems.Add($mi)
    }
}

$miTips = New-Object System.Windows.Forms.ToolStripMenuItem 'Hover tooltips'
$miTips.CheckOnClick = $true
$miTips.Checked = -not $script:tipsOff
$miTips.add_Click({
    $script:tipsOff = -not $this.Checked
    if ($script:tipsOff -and $tipForm.Visible) { $tipForm.Hide(); $script:tipCtrl = $null }
    Save-PanelState
})
[void]$gripMenu.Items.Add($miTips)
[void]$gripMenu.Items.Add('-')
$miClose = $gripMenu.Items.Add('Close panel')
$miClose.add_Click({ $script:exitReason = 'Close panel chosen in the menu'; $form.Close() })
[void]$gripMenu.Items.Add('-')
$miVer = $gripMenu.Items.Add("Claude Buttons v$CB_VERSION")
$miVer.Enabled = $false
$grip.ContextMenuStrip = $gripMenu
# Open the grip menu on left-click too (the grip looks clickable)
$grip.add_MouseUp({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $gripMenu.Show($grip, $_.Location) } })

# Fill a scope submenu ("this chat" / "global") with the whole catalog + a custom option.
# Picking a command pins it with that scope in ONE click - no separate scope toggle.
function Fill-PinScope($sub, [bool]$isGlobal) {
    $sub.DropDownItems.Clear()
    foreach ($entry in (Get-PinCatalog)) {
        $ci = New-Object System.Windows.Forms.ToolStripMenuItem ("$($entry.label)   ($($entry.text))")
        $ci.Tag = @{ entry = $entry; global = $isGlobal }
        $ci.add_Click({ $t = $this.Tag; Add-PinnedButton $t.entry $t.global })
        [void]$sub.DropDownItems.Add($ci)
    }
    [void]$sub.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $cust = New-Object System.Windows.Forms.ToolStripMenuItem (L 'custom')
    $cust.Tag = $isGlobal
    $cust.add_Click({
        $g = [bool]$this.Tag
        $txt = Show-TextDialog (L 'pinTitle') (L 'askText') ''
        if ([string]::IsNullOrWhiteSpace($txt)) { return }
        $suggest = ($txt -split "`n")[0].Trim(); if ($suggest.Length -gt 30) { $suggest = $suggest.Substring(0, 30) }
        $lbl = Show-InputDialog (L 'pinTitle') (L 'askLabel') $suggest
        if ($null -eq $lbl) { return }   # cancelled
        if ([string]::IsNullOrWhiteSpace($lbl)) { $lbl = $suggest }
        Add-PinnedButton @{ text = $txt.Trim(); label = $lbl.Trim(); short = $null } $g
    })
    [void]$sub.DropDownItems.Add($cust)
}

$piThis = New-Object System.Windows.Forms.ToolStripMenuItem (L 'onlyChat')
$piGlob = New-Object System.Windows.Forms.ToolStripMenuItem (L 'globalScope')
[void]$miPin.DropDownItems.Add($piThis)
[void]$miPin.DropDownItems.Add($piGlob)

# Rebuilt fresh every time the menu opens (reflects new skills, pinned buttons and language)
$gripMenu.add_Opening({
    [void][CkWin]::GetAsyncKeyState(0x01); [void][CkWin]::GetAsyncKeyState(0x02)
    $miPin.Text = L 'pinNew'
    $miClose.Text = L 'closePanel'
    $miLang.Text = L 'language'
    $subEn.Checked = ($script:lang -eq 'en')
    $subDa.Checked = ($script:lang -eq 'da')
    $miColors.Text = L 'colours'
    $miKebabBar.Text = L 'moveBar'
    Fill-KebabBarMenu
    $miSideSize.Text = L 'sideSize'
    Fill-SideSizeMenu
    foreach ($k in $script:ckKinds) {
        $script:miKind[$k].Text = L "kind_$k"
        Fill-ColorMenu $script:miKind[$k] $k
    }
    $piThis.Text = L 'onlyChat'; $piGlob.Text = L 'globalScope'
    Fill-PinScope $piThis $false
    Fill-PinScope $piGlob $true
})

# ---------- Button context menu (capture source on right mouse-down) ----------
$script:menuSource = $null
$btnMenu = New-Object System.Windows.Forms.ContextMenuStrip
$btnMenu.add_Opening({
    [void][CkWin]::GetAsyncKeyState(0x01); [void][CkWin]::GetAsyncKeyState(0x02)
    if ($this.SourceControl) { $script:menuSource = $this.SourceControl }
    $miRename.Text = L 'rename'
    $miEdit.Text = L 'editText'
    $miIcon.Text = L 'setIcon'
    $miToggle.Text = L 'toggleMode'
    # On a vertical bar the same gesture is up/down. dir +1 walks outward from the control row
    # (BottomUp lays Controls out from the bottom), so 'up' is the +1 direction.
    $srcBar = if ($script:menuSource -and $script:menuSource.Tag) { Get-ButtonBar $script:menuSource.Tag } else { 'row' }
    if ($srcBar -eq 'row') {
        $miLeft.Text = L 'moveLeft'
        $miRight.Text = L 'moveRight'
    } else {
        $miLeft.Text = L 'moveDown'
        $miRight.Text = L 'moveUp'
    }
    $miGroup.Text = L 'groupTitle'
    $miRemove.Text = L 'remove'
    $miIcon.Enabled = ($null -ne $script:iconFont)
    # A group button stands for a set, not a prompt: only its face (label + icon) is editable.
    # The rest operated on the buttons array, where a group has no row, so they used to look
    # available and then quietly do nothing.
    $isGrp = [bool]($script:menuSource -and $script:menuSource.Tag -and $script:menuSource.Tag.__isGroup)
    # Move stays live for a group: it reorders the whole group as one block on the bar.
    foreach ($mi in @($miEdit, $miToggle, $miGroup, $miRemove)) { $mi.Enabled = -not $isGrp }
    # A fresh open is never pre-armed: the confirm must be two clicks in ONE menu session.
    # The hold flag is cleared alongside it, so a stale hold can never swallow the first click
    # of the NEXT menu session.
    $script:dissolveArmedFor = $null
    $script:dissolveHoldOpen = $false
    $miDissolve.Text = L 'dissolve'
    $miDissolve.Visible = $isGrp
    if (-not $isGrp) { Fill-GroupMenu } else { $miGroup.DropDownItems.Clear() }
    $miBar.Text = L 'moveBar'
    Fill-BarMenu
    if ($script:menuSource -and $script:menuSource.Tag) { $miToggle.Checked = [bool]$script:menuSource.Tag.toggle } else { $miToggle.Checked = $false }
})
# Keep the menu OPEN after the arming click, or the "Confirm?" caption the user is supposed to
# click would be painted onto a menu that is already closing.
#
# What this actually does, as opposed to what it looks like it does: the handler cannot see WHICH
# item was clicked, so $dissolveHoldOpen is consumed by the next ItemClicked close attempt
# whatever caused it. Arm dissolve, then click Rename instead, and the Rename handler runs AND
# the close is cancelled - the menu stays open on a click that was meant to dismiss it. It is
# cosmetic rather than dangerous: nothing is destroyed, the flag is spent either way, and every
# non-ItemClicked reason (clicking away, Escape) still disarms, so an armed dissolve can never
# survive into a LATER menu session. Left as-is deliberately: narrowing it means threading the
# clicked item into the Closing handler, and that is a live GUI interaction path that cannot be
# exercised by this repo's headless tests, so the change would ship unverified to fix a wart.
$btnMenu.add_Closing({
    if ($script:dissolveHoldOpen -and
        $_.CloseReason -eq [System.Windows.Forms.ToolStripDropDownCloseReason]::ItemClicked) {
        $script:dissolveHoldOpen = $false   # one click only
        $_.Cancel = $true
    } else {
        $script:dissolveArmedFor = $null
        $script:dissolveHoldOpen = $false
    }
})

$miRename = $btnMenu.Items.Add('Rename...')
$miEdit   = $btnMenu.Items.Add('Edit text/prompt...')
$miIcon   = $btnMenu.Items.Add('Set icon...')

$miEdit.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        $val = Show-TextDialog (L 'editTextTitle') (L 'askText') ([string]$t.text)
        if ($null -eq $val -or [string]::IsNullOrWhiteSpace($val)) { return }
        $ok = Update-Buttons { param($btns)
            foreach ($b in $btns) { if (Same-Button $b $t) { $b.text = $val.Trim() } }
            $btns
        }
        if ($ok) { Rebuild-Buttons }
    } catch { Write-CkLog "Edit text error: $($_.Exception.Message)" }
})
$miToggle = $btnMenu.Items.Add('On/off (toggle) mode')
$miLeft   = $btnMenu.Items.Add('Move left')
$miRight  = $btnMenu.Items.Add('Move right')
[void]$btnMenu.Items.Add('-')
$miGroup = $btnMenu.Items.Add('Move to group...')
$miBar   = $btnMenu.Items.Add('Move to bar')
$miDissolve = $btnMenu.Items.Add('Dissolve group')
$miRemove = $btnMenu.Items.Add('Remove this button')

# Assign a button to a named group (or clear it). Grouped buttons collapse behind one group
# button in the row and open in its flyout, which is how a crowded control row stays usable.
function Set-ButtonGroup([string]$gname) {
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        if ($t.__isGroup) { return }   # a group button is not itself groupable
        # Snap onto the casing that already exists, so joining "deploy" to "Deploy" files the
        # button under the group the user can actually see. See Resolve-GroupName.
        $gname = Resolve-GroupName $gname
        $ok = Update-Buttons { param($btns)
            $btns = @($btns)
            # A group must not straddle two bars. Set-ButtonBar already enforces that when a
            # group MOVES (it drags the whole membership along); joining one has to honour the
            # same invariant from the other direction, or a left-bar button joining a row-bar
            # group splits it - and the two strips then disagree about what the group contains,
            # so the same group shows two different faces and its members render twice.
            # The joiner adopts the bar the group already lives on.
            $destBar = $null
            if ($gname) {
                foreach ($b in $btns) {
                    if (([string]$b.group -eq $gname) -and -not (Same-Button $b $t)) { $destBar = Get-ButtonBar $b; break }
                }
            }
            foreach ($b in $btns) {
                if (Same-Button $b $t) {
                    if ($gname) {
                        $b | Add-Member -NotePropertyName group -NotePropertyValue $gname -Force
                        if ($destBar -eq 'row') { $b.PSObject.Properties.Remove('bar') }
                        elseif ($destBar) { $b | Add-Member -NotePropertyName bar -NotePropertyValue $destBar -Force }
                    }
                    else { $b.PSObject.Properties.Remove('group') }
                }
            }
            $btns
        }
        if ($ok) { Hide-GroupFlyout; Rebuild-Buttons }
    } catch { Write-CkLog "Set group error: $($_.Exception.Message)" }
}

function New-ButtonGroup {
    $val = Show-InputDialog (L 'groupTitle') (L 'groupAsk') ''
    if ($null -eq $val) { return }   # cancelled
    # Cancel and "nothing usable typed" are different answers, and only cancel was handled:
    # "   " trims to '', and Set-ButtonGroup '' is the code path that REMOVES a button from its
    # group. So asking to create a group and typing spaces silently ungrouped the button - the
    # opposite of what was asked for, with no message. Empty-after-trim is now a no-op.
    if ([string]::IsNullOrWhiteSpace($val)) { return }
    Set-ButtonGroup $val.Trim()
}

# Every group that exists right now: the names buttons refer to, plus any that only have a
# saved definition (icon/label) because their last member was moved out.
function Get-GroupNames {
    $names = @()
    try {
        foreach ($b in $script:config.buttons) {
            $n = [string]$b.group
            if ($n -and $names -notcontains $n) { $names += $n }
        }
    } catch {}
    try {
        foreach ($p in $script:config.groups.PSObject.Properties) {
            if ($names -notcontains $p.Name) { $names += $p.Name }
        }
    } catch {}
    return ($names | Sort-Object)
}

# Existing groups as a submenu, listed by LABEL, with the current one ticked. Typing the name
# into a prompt meant knowing it exactly - and a group shows on the bar as a glyph, so its
# name is not written anywhere on screen. Rebuilt on every open, so a group made a moment ago
# is already in the list.
# Which bar this button lives on. A group moves as a unit, so its members follow it.
function Fill-BarMenu {
    $miBar.DropDownItems.Clear()
    $cur = 'row'
    if ($script:menuSource -and $script:menuSource.Tag) { $cur = Get-ButtonBar $script:menuSource.Tag }
    foreach ($bar in $script:ckBars) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem (L "bar_$bar")
        $mi.Tag = $bar
        $mi.Checked = ($bar -eq $cur)
        $mi.add_Click({ Set-ButtonBar $script:menuSource.Tag ([string]$this.Tag) })
        [void]$miBar.DropDownItems.Add($mi)
    }
}

function Fill-GroupMenu {
    $miGroup.DropDownItems.Clear()
    $cur = if ($script:menuSource -and $script:menuSource.Tag) { [string]$script:menuSource.Tag.group } else { '' }
    foreach ($n in (Get-GroupNames)) {
        $def = Get-GroupDef $n
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem ([string]$def.label)
        $mi.Tag = $n
        $mi.Checked = ($n -eq $cur)
        $mi.add_Click({ Set-ButtonGroup ([string]$this.Tag) })
        [void]$miGroup.DropDownItems.Add($mi)
    }
    if ($miGroup.DropDownItems.Count -gt 0) {
        [void]$miGroup.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    }
    $miNew = New-Object System.Windows.Forms.ToolStripMenuItem (L 'groupNew')
    $miNew.add_Click({ New-ButtonGroup })
    [void]$miGroup.DropDownItems.Add($miNew)
    if ($cur) {
        $miNone = New-Object System.Windows.Forms.ToolStripMenuItem (L 'groupNone')
        $miNone.add_Click({ Set-ButtonGroup '' })
        [void]$miGroup.DropDownItems.Add($miNone)
    }
}

# Dissolve: the members become plain buttons again, in place. They already carry the group's
# bar (moving a group sets it on every member), and they already sit where the group face did,
# so dropping the group field alone leaves them on the same bar in the same position. The
# orphaned group definition is pruned by Update-Buttons.
#
# Dissolving DISCARDS things: the orphan prune in Update-Buttons drops the group definition, so
# the custom icon and label the user chose for the group are gone, recreatable only by hand.
# And it sits directly under "Remove this button" in the same menu. This codebase already has a
# convention for an action that discards something - the /clear button ships with confirm = $true
# and takes two clicks within 3 s, showing L 'confirm' in between - so dissolve gets the same
# rule rather than a new one.
$script:dissolveArmedFor = $null
$script:dissolveArmedAt = Get-Date '2000-01-01'
$script:dissolveHoldOpen = $false
# Set the menu item's caption. A separate function ONLY so the two-click decision below can be
# exercised headlessly - the arming logic itself stays in the handler, where it is the thing
# under test.
function Set-DissolveLabel([string]$key) { try { $miDissolve.Text = L $key } catch {} }
$miDissolve.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag -and $src.Tag.__isGroup)) { return }
        $g = [string]$src.Tag.group
        # First click ARMS and changes nothing on disk. Same 3 s window as the button path.
        if (($script:dissolveArmedFor -ne $g) -or (((Get-Date) - $script:dissolveArmedAt).TotalSeconds -gt 3)) {
            $script:dissolveArmedFor = $g
            $script:dissolveArmedAt = Get-Date
            # Hold the menu open for THIS click only. The flag is consumed by the very next
            # close attempt, so clicking any OTHER item afterwards closes the menu normally
            # instead of being swallowed by an arm that is still pending.
            $script:dissolveHoldOpen = $true
            Set-DissolveLabel 'confirm'
            return
        }
        $script:dissolveArmedFor = $null
        Set-DissolveLabel 'dissolve'
        $ok = Update-Buttons {
            param($btns)
            foreach ($b in $btns) { if ([string]$b.group -eq $g) { $b.PSObject.Properties.Remove('group') } }
            $btns
        }
        if ($ok) { Hide-GroupFlyout; Rebuild-Buttons }
    } catch { Write-CkLog "Dissolve group error: $($_.Exception.Message)" }
})

$miIcon.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        $val = Show-IconPicker ([string]$t.icon)
        if ($null -eq $val) { return }   # cancelled
        # A group button is synthetic - it is not a row in the buttons array, so the
        # Same-Button walk below can never match it. Its icon lives on the group def.
        if ($t.__isGroup) {
            if (Set-GroupProp $t.group 'icon' $val) { Hide-GroupFlyout; Rebuild-Buttons }
            return
        }
        $ok = Update-Buttons { param($btns)
            foreach ($b in $btns) {
                if (Same-Button $b $t) {
                    if ($val) { $b | Add-Member -NotePropertyName icon -NotePropertyValue $val -Force }
                    else { $b.PSObject.Properties.Remove('icon') }
                }
            }
            $btns
        }
        if ($ok) { Rebuild-Buttons }
    } catch { Write-CkLog "Set icon error: $($_.Exception.Message)" }
})

$miToggle.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        $ok = Update-Buttons { param($btns)
            foreach ($b in $btns) {
                if (Same-Button $b $t) {
                    if ($b.toggle) { $b.PSObject.Properties.Remove('toggle') }
                    else { $b | Add-Member -NotePropertyName toggle -NotePropertyValue $true -Force }
                }
            }
            $btns
        }
        if ($ok) { $script:toggleState.Remove((Get-ButtonKey $t)); Rebuild-Buttons }
    } catch { Write-CkLog "Toggle mode error: $($_.Exception.Message)" }
})

$miRemove.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        # Take the reference hint BEFORE Update-Buttons replaces $script:config with the fresh
        # parse - afterwards the clicked object is no longer in the array and the hint is gone.
        $hint = Get-TagIndex $t
        $script:removeAmbiguous = $false
        $ok = Update-Buttons {
            param($btns)
            $all = @($btns)
            $idx = Get-TargetIndex $all $t $hint
            # Unchanged, NOT null: Update-Buttons assigns the transform's output to
            # $fresh.buttons unconditionally, so a transform that declines must still hand back
            # the full array it was given.
            if ($idx -eq -2) { $script:removeAmbiguous = $true; return $all }
            if ($idx -lt 0) { return $all }
            # Exactly ONE row leaves, chosen by index. Never a value filter: that is what turned
            # one deletion into several.
            $out = @()
            for ($i = 0; $i -lt $all.Count; $i++) { if ($i -ne $idx) { $out += $all[$i] } }
            # Returned BARE, not as `, $out`. Update-Buttons does `@(& $transform ...)`, and @()
            # wraps the transform's PIPELINE OUTPUT - so a comma-wrapped array arrives as one
            # element that IS an array, and buttons.json is written with the whole array nested
            # inside itself. (Measured, not assumed: it produced "buttons": [ [ {...} ] ], which
            # loads as a single unusable button and hides every real one.) Emitting $out bare
            # enumerates it: N elements stay N, one stays one, and none stays an empty array.
            $out
        }
        if ($script:removeAmbiguous) { Show-SendWarning (L 'removeAmbiguous'); return }
        if ($ok) { Rebuild-Buttons }   # fjerner ogsaa kloner paa spejl-strimlerne
    } catch { Write-CkLog "Remove error: $($_.Exception.Message)" }
})

$miRename.add_Click({
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        $new = Show-InputDialog (L 'renameTitle') (L 'renameAsk') ([string]$t.label)
        if ([string]::IsNullOrWhiteSpace($new)) { return }
        # Groups are not rows in the buttons array; their label lives on the group def.
        if ($t.__isGroup) {
            if (Set-GroupProp $t.group 'label' $new) { Hide-GroupFlyout; Rebuild-Buttons }
            return
        }
        if (Update-Buttons { param($btns) foreach ($b in $btns) { if (Same-Button $b $t) { $b.label = $new } }; $btns }) {
            Rebuild-Buttons
        }
    } catch { Write-CkLog "Rename error: $($_.Exception.Message)" }
})

# The bar shows BLOCKS, not buttons: an ungrouped button is one block, and a whole group is a
# single block sitting where its first member is. Left/right has to swap blocks - swapping raw
# array entries would drag one member out of its group and leave the rest behind.
function Get-ButtonBlocks($btns) {
    $blocks = @(); $seen = @{}
    foreach ($b in $btns) {
        $g = [string]$b.group
        if ($g) {
            if ($seen.ContainsKey($g)) { continue }
            $seen[$g] = $true
            $blocks += , @{ key = "g:$g"; items = @($btns | Where-Object { [string]$_.group -eq $g }) }
        } else {
            $blocks += , @{ key = $null; items = @($b) }
        }
    }
    return $blocks
}

# Reorder a button WITHIN its group, i.e. inside the flyout. Same gesture as on the bar, but
# the neighbours are the other members rather than the other blocks.
function Move-GroupMember($t, [int]$dir) {
    Update-Buttons {
        param($btns)
        $btns = @($btns)
        $g = [string]$t.group
        $idxs = @()
        for ($i = 0; $i -lt $btns.Count; $i++) { if ([string]$btns[$i].group -eq $g) { $idxs += $i } }
        $pos = -1
        for ($k = 0; $k -lt $idxs.Count; $k++) { if (Same-Button $btns[$idxs[$k]] $t) { $pos = $k } }
        if ($pos -lt 0) { return $btns }
        $np = $pos + $dir
        if ($np -lt 0 -or $np -ge $idxs.Count) { return $btns }   # already at the end
        $a = $idxs[$pos]; $b = $idxs[$np]
        $tmp = $btns[$a]; $btns[$a] = $btns[$b]; $btns[$b] = $tmp
        $btns
    }
}

function Move-PinButton([int]$dir) {
    try {
        $src = $script:menuSource
        if (-not ($src -and $src.Tag)) { return }
        $t = $src.Tag
        # Inside the flyout the gesture means "reorder within this group".
        $inFlyout = $false
        try { $inFlyout = ($script:flyForm -and $src.FindForm() -eq $script:flyForm -and -not $t.__isGroup) } catch {}
        if ($inFlyout) {
            if (Move-GroupMember $t $dir) { Hide-GroupFlyout; Rebuild-Buttons }
            return
        }
        $ok = Update-Buttons {
            param($btns)
            $btns = @($btns)
            # Reorder only within this button's OWN bar. Ordering across the whole array would
            # let a move on one bar reshuffle another, since the bars share the array.
            $bar = Get-ButtonBar $t
            $idxs = @()
            for ($i = 0; $i -lt $btns.Count; $i++) { if ((Get-ButtonBar $btns[$i]) -eq $bar) { $idxs += $i } }
            $blocks = @(Get-ButtonBlocks @($idxs | ForEach-Object { $btns[$_] }))
            # A group is identified by name (it owns no row); a plain button by value.
            $bi = -1
            for ($i = 0; $i -lt $blocks.Count; $i++) {
                if ($t.__isGroup) {
                    if ($blocks[$i].key -eq "g:$([string]$t.group)") { $bi = $i; break }
                } elseif (-not $blocks[$i].key) {
                    if (Same-Button $blocks[$i].items[0] $t) { $bi = $i; break }
                }
            }
            if ($bi -lt 0) { return $btns }
            $nb = $bi + $dir
            if ($nb -lt 0 -or $nb -ge $blocks.Count) { return $btns }   # already at the end
            $tmp = $blocks[$bi]; $blocks[$bi] = $blocks[$nb]; $blocks[$nb] = $tmp
            $out = @()
            foreach ($blk in $blocks) { $out += $blk.items }
            for ($k = 0; $k -lt $idxs.Count; $k++) { $btns[$idxs[$k]] = $out[$k] }
            $btns
        }
        if ($ok) { Hide-GroupFlyout; Rebuild-Buttons }   # sync the order across all strips
    } catch { Write-CkLog "Move error: $($_.Exception.Message)" }
}
$miLeft.add_Click({ Move-PinButton -1 })
$miRight.add_Click({ Move-PinButton 1 })

# ---------- Click behavior ----------
function Test-CursorInDropDown($dd) {
    if (-not $dd.Visible) { return $false }
    $p = [System.Windows.Forms.Cursor]::Position
    if ($dd.Bounds.Contains($p)) { return $true }
    foreach ($it in $dd.Items) {
        if ($it -is [System.Windows.Forms.ToolStripMenuItem] -and $it.DropDown -and $it.DropDown.Visible) {
            if (Test-CursorInDropDown $it.DropDown) { return $true }
        }
    }
    return $false
}

$script:sending = $false
$script:menuAway = 0
$script:armedBtn = $null
$script:armedAt = Get-Date '2000-01-01'
$script:stateGlobLast = Get-Date '2000-01-01'
$script:retopAt = Get-Date '2000-01-01'   # last top-most band check (see the tick)

function Test-TargetForeground {
    [CkWin]::GetForegroundWindow() -eq $script:target
}

# Best-effort: focus the message box of the SPECIFIC pane whose strip was clicked, so in a
# multi-pane grid the keystrokes land in that pane's chat and not wherever focus drifted.
# The composer sits just above the clicked strip, so we pick the editable control that is
# above the strip and nearest it horizontally. Fails safe: if none is found, focus is left
# alone and the send proceeds exactly as before (no regression).
# The pane a strip is BOUND to (main strip = first pane, mirror i = pane i+1). The send path
# must target this pane's own composer element, not re-derive one from geometry: in a tight
# grid an adjacent pane's composer can score closer and the text lands in the wrong chat.
function Get-PaneForForm($frm) {
    if (-not $frm) { return $null }
    # A button inside the group flyout belongs to the pane of the strip that opened it - the
    # flyout is its own window and maps to no pane, which would fall back to geometric guessing
    # and send to a neighbouring chat.
    $frm = Resolve-StripForm $frm
    if (-not $frm) { return $null }
    if ($frm -eq $form) { if ($script:panes.Count -gt 0) { return $script:panes[0] }; return $null }
    for ($i = 0; $i -lt $script:mirrors.Count; $i++) {
        if ($script:mirrors[$i].Form -eq $frm) {
            $idx = $i + 1
            if ($idx -lt $script:panes.Count) { return $script:panes[$idx] }
            return $null
        }
    }
    # Side strips are their own array and are NEVER in $script:mirrors, so every left/right-bar
    # button used to resolve to $null and fall through to the geometric guess. That guess cannot
    # work for a side bar at all: it only accepts composers ABOVE the strip, and a side strip is
    # anchored well above its own composer - so this pane's composer is rejected, and in a
    # stacked layout a NEIGHBOURING pane's composer can pass instead and take the prompt.
    # Two strips per pane, in pane order: strip si belongs to pane floor(si/2). Derived
    # positionally, the same way Rebuild-Buttons and the tick derive it, so there is no second
    # copy of the mapping to drift. [Math]::Floor, not [int] - [int] ROUNDS in PowerShell.
    for ($i = 0; $i -lt $script:sideStrips.Count; $i++) {
        if ($script:sideStrips[$i].Form -eq $frm) {
            $sIdx = [int][Math]::Floor($i / 2)
            if ($sIdx -lt $script:panes.Count) { return $script:panes[$sIdx] }
            return $null
        }
    }
    return $null
}

# May the geometric composer guess be used for this strip form? THE WRONG-CHAT INVARIANT.
#
# The guess models ONE shape: a horizontal ROW strip docked just below its own composer, so it
# scores composers sitting ABOVE the strip. Only the primary row strip ($form) and the mirror
# row strips have that shape. A vertical SIDE strip is anchored well above its own composer, so
# that filter rejects this pane's composer and can instead match a NEIGHBOURING pane's - i.e.
# the prompt is typed into a different conversation. So: row strips may guess, nothing else may.
#
# This is a separate, pure function on purpose. Inline in Invoke-PillClick it could only ever be
# tested by reading the source, and a source-shape test cannot tell a correct predicate from a
# broken one - `($sf -eq $form) -or ($null -ne $script:mirrors)` reinstates the whole hazard
# while still "mentioning $form and $script:mirrors". As a function its VALUE is asserted
# directly for a primary form, a mirror, a side strip, $null and an unrelated form.
#
# Fails CLOSED: anything not positively identified as a row strip returns $false, and the
# caller then abandons the send and tells the user rather than guessing.
function Test-CanGuessFrom($sf) {
    if (-not $sf) { return $false }
    if ($sf -eq $form) { return $true }
    # -eq on the ELEMENT, never on the array: `$script:mirrors -contains $sf` compares against
    # the mirror records, not their .Form, and `$null -ne $script:mirrors` is not a test of
    # anything at all. Each mirror's own Form must match.
    foreach ($m in $script:mirrors) { if ($m.Form -eq $sf) { return $true } }
    return $false
}

# Current text of a composer, read through UIA TextPattern. Chromium exposes contenteditables
# as a read-only TextPattern, which is enough to see what actually landed. Verified on this
# app: the pattern resolves directly on the "Prompt" group. Returns $null when nothing is
# readable - which must be treated as "unknown", never as "empty".
function Get-ComposerText($el) {
    if (-not $el) { return $null }
    try {
        $txt = $el.ReadText()
        if ($null -ne $txt) { return [string]$txt }
    } catch {}
    try {
        $d = $el.FindFirstText()
        if ($d) {
            $txt2 = $d.ReadText()
            if ($null -ne $txt2) { return [string]$txt2 }
        }
    } catch {}
    return $null
}
# WHY THE COMPARISON IS NOT TEXT EQUALITY.
#
# MEASURED against the live app, not assumed. Pasting a 12,752-character markdown button and
# reading the composer back gave 12,259 characters, and the read-back diverged at character 62:
#
#   payload : ...AI-agentpanel ```text Du skal gennemfoere...
#   composer: ...AI-agentpanel Du skal gennemfoere...
#
# The composer RENDERS markdown. A fenced code block loses its backticks AND its language word;
# bold loses its asterisks. The accessibility layer exposes rendered content, not source. So the
# payload and the read-back differ in their CHARACTERS, and no amount of whitespace normalising
# can reconcile them - two earlier attempts at exactly that both shipped a panel that refused to
# send every formatted button.
#
# What IS reliable is the words. Rendering deletes a few of them (fence languages) and reflows
# the rest, but it does not invent words and it does not reorder them.
#
# VERIFY THE DELTA, NOT THE TOTAL. Every earlier version of this compared AGGREGATES over the
# whole read-back - word coverage between the payload and all of `observed`, plus size ceilings
# on the total. Aggregates cannot prove that the new content in the box CAME FROM the payload,
# and three counterexamples all returned Confirmed against the real -PasteProbe seam:
#
#   1. baseline "\n" / payload "/review" / observed "xx/review\n"
#      Two foreign characters rode in under the absolute size allowance.
#   2. baseline "\n" / payload "send alpha beta gamma" / observed "send omega beta gamma\n"
#      One substituted word out of four sat inside the floor(n/4) missing-word cap.
#   3. baseline "review review\n" / payload "/review" / observed "review review\n"
#      NOTHING LANDED. The user's own draft already contained the payload's words, so coverage
#      was satisfied, and the baseline alone cleared the 60% size floor. The panel then pressed
#      Enter and submitted the user's draft. This is the one that makes aggregates unfixable by
#      tuning: no threshold distinguishes "the payload arrived" from "the draft already looked
#      like the payload", because the measurement never looked at what CHANGED.
#
# So: require `observed` to begin with the rendered `baseline`, subtract it, and judge only the
# DELTA - the text the paste actually added. An unchanged composer yields an empty delta, whose
# word coverage is 0, and 0 coverage can never clear the allowance (the allowance is capped at
# floor(n/4), which is strictly less than n for every n). Case 3 therefore cannot confirm by
# construction rather than by threshold.
#
# The delta is then checked in BOTH directions, which is what the aggregates conflated:
#
#   (a) DERIVATION - every word in the delta must occur in the payload, IN ORDER. Rendering only
#       ever deletes, so a genuine delta is an ordered subset of the payload. This forbids
#       invented or substituted words outright and is what refuses cases 1 and 2.
#   (b) COVERAGE   - enough of the payload's words must appear in the delta, in order, allowing
#       the same small shortfall as before for the ones rendering eats. This is what refuses
#       case 3, and a half-landed paste.
#   (c) SYMBOLS    - the same ordered-subset rule over non-alphanumeric characters. Without it a
#       clipboard of pure punctuation or emoji is invisible to (a) and (b).
#   (d) SIZE       - the delta may not be LARGER than the payload in either character class.
#       Rendering only deletes, so any growth is content we did not paste.
#
# (a) and (c) are subset checks, so they are inherently permissive to deletion - which is exactly
# what markdown rendering does, and why a fenced or bold button still confirms.
#
# THE BASELINE IS NOT "" AND IT IS NOT "\n". AN EMPTY COMPOSER READS AS ITS PLACEHOLDER.
#
# MEASURED, read-only, against the live app: an empty composer's TextPattern returns
# "Type / for commands\n" - 20 characters - and its UIA children are
# [Text 'Type / for commands', Text '\n' (class ProseMirror-trailingBreak)]. The moment the paste
# lands the placeholder is GONE and the box holds the pasted text alone.
#
# So for the overwhelmingly common case - clicking a button into an empty composer - `observed`
# can NEVER begin with `baseline`. 1.10.2 shipped with a bare prefix check and every such send
# was refused: four consecutive live clicks logged "Paste did not land as expected". The tests
# missed it because every fixture used "\n" for an empty composer, a shape the real app does not
# produce.
#
# WHY NOT JUST RECOGNISE THE PLACEHOLDER. Two ways were considered and both were rejected:
#   - STRUCTURALLY, through the UIA tree. Measured: the placeholder is a plain Text child with an
#     EMPTY ClassName and no AutomationId - i.e. structurally indistinguishable from the Text node
#     a one-line draft would produce. There is no marker to key on. Worse, confirming that a
#     DRAFTED composer differs would require typing into the live app, so the premise could not be
#     verified even in principle here.
#   - AS A STRING, hardcoded or as a config knob beside uiaComposerName. "Type / for commands" is
#     app-specific English prose. Any Claude update or a localised UI changes it, and the failure
#     mode is not a degraded feature - it is THIS regression again, every send refused, silently.
#     A knob that must be correct for the product to work at all is a knob that will be wrong.
#   - LEARNED AT RUNTIME. Proposed at review: right after a confirmed send the composer is empty,
#     so read it there and cache whatever comes back as "the placeholder", in whatever language,
#     re-learned automatically across app updates. It does not hold up, for four reasons and any
#     one of them is disqualifying. (i) The clear is ASYNCHRONOUS - we would have to poll for it,
#     and the only way to recognise that the clear has happened is to know the placeholder, which
#     is the thing being learned. (ii) It is a read that can be WRONG - too early, or after the
#     user has started typing - and the value it produces is not a display string, it is a
#     standing AUTHORISATION to treat a baseline as empty. Mis-learn a habitual draft once and
#     that draft is silently discardable from then on: an unreliable read converted into a
#     permanent safety decision, which is backwards for a fail-closed path. (iii) Before the first
#     confirmed send of each run there is nothing cached, so the fallback would be refused and
#     every send into an empty composer would fail - the exact total-loss failure hardcoding was
#     rejected for, now on every launch. Persisting it to disk only makes a stale value permanent.
#     (iv) It cannot be verified here at all: confirming what the composer reads back after Enter
#     requires driving the live app, and unverified premises about this read-back are precisely
#     what shipped the three regressions above.
#
# AND THE DECIDING ARGUMENT, which applies to hardcoding and learning alike: THE FALLBACK IS THE
# DOMINANT PATH, not an edge case. An empty composer is the normal state when a button is clicked,
# and an empty composer reads as the placeholder, which the paste REPLACES - so `observed` does not
# begin with `baseline` and the fallback is taken. Measured on the real pair: the genuine 12,752-
# character button into the genuine empty composer takes the fallback. Any scheme that gates the
# fallback on correctly identifying the placeholder therefore gates EVERY ORDINARY SEND on it.
#
# So the residual risk is accepted, with eyes open. The counter-example is real: baseline
# "bevar dette udkast", payload "/review", read-back "/review" - the whole box is payload-derived,
# it Confirms, and the draft is gone. But note what is and is not lost. The draft was destroyed by
# the Ctrl+V that replaced a select-all or landed in a remounted composer; REFUSING would not give
# it back, because by the time we read the box it is already gone. What refusing would preserve is
# only the chance to Ctrl+Z it, at the price of the button not working. And what gets sent is
# verified payload-derived - the text of the button the user just clicked, not foreign content:
# the leak classes (1), (2) and (3) are still refused by derivation, which is the property this
# whole path exists for. Losing one recoverable draft is worse than nothing; a panel that cannot
# send at all is worse still, and far more likely - it has happened three times in one day, and
# every time a human clicking a button was the only thing that noticed.
#
# INSTEAD, MAKE THE PREFIX CHECK FALL BACK, and never name the placeholder at all. If `observed`
# begins with `baseline`, subtract it and judge the delta, exactly as before. If it does NOT, do
# not refuse outright - judge the ENTIRE read-back under the SAME four rules. That is not a
# loosening: the whole box then has to be payload-derived, which is precisely the standard the
# empty case is held to anyway (there the delta IS the whole box).
#
# WHY THE FALLBACK STILL REFUSES "NOTHING LANDED" - the defect (3) below, the important one.
# The fallback is reachable ONLY when the prefix check fails, and when nothing lands the prefix
# check CANNOT fail: `observed` is then character-for-character the `baseline` we captured, so it
# trivially starts with it, the delta is empty, coverage is 0, and 0 can never clear an allowance
# capped at floor(n/4). This holds for a draft AND for an empty composer, because the placeholder
# is simply what the baseline read returned. Case 3 is refused by the same construction as before
# - the fallback never sees it. (It is also why the fallback must NOT be tried as a second chance
# when the prefix holds but the delta is rejected: that WOULD re-expose case 3.)
#
# KNOWN LIMITATION (deliberate, and narrower than it was): this still assumes the paste does not
# interleave. If the caret sits mid-draft, `observed` neither starts with the baseline nor is
# wholly payload-derived - the surviving draft words are not in the payload - so derivation fails
# and the send is REFUSED. Safe direction: nothing is sent and nothing is lost. A paste that
# REPLACES a selected draft now confirms rather than being refused, and what is submitted is
# verified payload-derived; the draft was destroyed by the user's own selection, not by us.
# Neither is automatically testable here, because positioning a caret requires synthetic input.
#
# Rendering deletes a few payload words (fence languages), so the coverage side needs an
# ABSOLUTE allowance as well as a proportional one. A percentage alone fails on short payloads:
# a five-word button containing one code fence loses 20% of its words to rendering and was
# refused, while the same fence in a 1,416-word button costs 0.07%.
$script:MaxMissingWords    = 3      # or 2% of the payload's words, whichever is larger,
$script:MaxMissingFraction = 0.02   # but NEVER more than a quarter of the payload (see below)
# The delta may not exceed the payload AT ALL. This used to be a ceiling over the TOTAL with a
# rounding margin of 2 characters, and that margin is precisely how case 1 above got in: two
# foreign characters are a rounding error against a total, but they are 100% foreign against a
# delta. Measured against a delta the bound is exact, so there is no margin to spend.
$script:MinSizeFraction    = 0.60   # below this, too little landed to be our payload at all

# Drop the info-string of a fenced code block: the whole ```lang line, markers and language.
# The renderer consumes both, so counting the language as a payload word charged one "missing
# word" per fence. With an allowance of max(3, 2%), any button with four or more fenced blocks
# under ~150 words was silently refused - the same false refusal 1.8.0 and 1.8.1 shipped, moved
# rather than removed. Widening the allowance would have been the wrong fix: it would have
# bought compatibility with a weaker leak bound. Removing what the renderer removes is exact.
function Remove-FenceInfoStrings([string]$s) {
    ($s -replace '(?m)^[ \t]*(```|~~~)[^\r\n]*$', '')
}
function Get-CompareWords([string]$s) {
    @([regex]::Matches((Remove-FenceInfoStrings $s), '[\p{L}\p{N}]+') | ForEach-Object { $_.Value.ToLowerInvariant() })
}
# Everything that is NOT a letter, a digit or whitespace: punctuation, symbols, emoji. The
# symbol side of the derivation check works on these as a SEQUENCE, not a count, because a count
# is an aggregate and aggregates are what let case 1 through.
function Get-CompareSymbols([string]$s) {
    @([regex]::Matches((Remove-FenceInfoStrings $s), '[^\p{L}\p{N}\s]') | ForEach-Object { $_.Value })
}
# Words AND symbols as ONE sequence, in document order. The derivation check used to run the two
# ordered-subset tests over INDEPENDENT sequences, so a read-back could satisfy both while
# interleaving them differently from the payload. Measured through the -PasteProbe seam, all three
# of these were Confirmed and would have been submitted:
#
#   payload "alfa /beta"          read back as "/alfa beta"
#   payload "gennemgaa: min kode" read back as "gennemgaa min kode:"
#   payload "sig \"ja\" nu"       read back as "\"sig ja\" nu"
#
# Each has the identical word sequence and the identical symbol sequence as the payload, and
# identical sizes in both character classes, so nothing in (a), (b), (c) or (d) could see the
# move. Checking ONE interleaved stream sees it, because the relative order of a symbol and its
# neighbouring words is now part of what must be derived.
#
# This is strictly stronger than the two separate checks and cannot refuse anything they accept
# for a legitimate reason: an ordered subset of the combined stream projects to an ordered subset
# of each class, and markdown rendering only ever DELETES tokens, which a subset check permits
# freely. VERIFIED against the real pair rather than argued: the genuine 12,752-character button
# and its genuine 12,259-character read-back give 2,038 payload tokens and 2,034 candidate tokens,
# and the combined subset still holds - so a real fenced, bolded button still confirms.
function Get-CompareTokens([string]$s) {
    @([regex]::Matches((Remove-FenceInfoStrings $s), '[\p{L}\p{N}]+|[^\p{L}\p{N}\s]') | ForEach-Object {
        if ($_.Value -match '^[\p{L}\p{N}]') { $_.Value.ToLowerInvariant() } else { $_.Value }
    })
}
# The composer's read-back always carries a trailing newline: an "empty" Chromium composer reads
# as "\n", a draft as "draft\n". Strip it (and normalise CRLF) before the prefix check, or an
# empty composer's baseline "\n" is not a prefix of the observed "/review\n" and every single
# send is refused. Trailing newlines ONLY - no other whitespace is touched, because collapsing
# whitespace is what blunted contamination detection in two earlier attempts.
function Get-ComposerCore([string]$s) { (($s -replace "`r`n?", "`n") -replace "`n+\z", '') }
# Is every element of $subset present in $superset, IN ORDER? (Not contiguously - rendering
# deletes from the middle.) This is the anti-injection direction: it can only be satisfied by
# elements that genuinely came from the source, so a substituted or invented word fails it even
# when the totals match exactly.
#
# Naming, because the reviewer's sketch called these ($needle, $haystack): that reads as "find
# this block inside that text", which is NOT the relation here and got the argument order
# questioned twice. The relation is subset-of, and the order is (what landed, what we sent).
function Test-IsOrderedSubsetOf($subset, $superset) {
    # Re-wrap both. PowerShell UNROLLS a single-element array when it is passed as an argument,
    # so a one-word delta arrives as a bare string - and indexing a string yields CHARACTERS.
    # Same trap that made Get-WordCoverage report 0% for a one-word payload.
    $sub = @($subset); $sup = @($superset)
    if ($sub.Count -eq 0) { return $true }   # nothing landed that needs justifying
    $j = 0
    foreach ($v in $sup) {
        if ($j -lt $sub.Count -and $v -ceq $sub[$j]) { $j++ }
    }
    return ($j -eq $sub.Count)
}
function Get-AlnumLength([string]$s) { ($s -replace '[^\p{L}\p{N}]', '').Length }
# Everything that is NOT a letter or digit: punctuation, symbols, emoji, whitespace.
# The size ceiling counted alnum only, so injected non-alnum content was UNBOUNDED - a clipboard
# of emoji or punctuation of any length rode in and was Confirmed. Rendering only deletes
# markdown syntax, which is non-alnum, so this count can shrink a great deal but must never grow.
function Get-NonAlnumLength([string]$s) { ($s -replace '[\p{L}\p{N}]', '').Length }

# In-order word coverage with a bounded look-ahead on BOTH sides. A strict two-pointer walk
# deadlocks: the payload word 'text' (a fence language) is absent from the read-back, so the
# payload pointer never advanced past it and a PERFECT paste measured 0.64% coverage.
function Get-WordCoverage($payloadWords, $observedWords) {
    # Re-wrap in @(). PowerShell UNROLLS a single-element array when it is passed as an
    # argument, so a one-word payload arrives here as a bare string - and indexing a string
    # yields CHARACTERS. A one-word payload then measured 0% coverage and the panel refused a
    # perfectly good paste. Same family as the if-expression unrolling fixed in Get-JsonDepth.
    $pw = @($payloadWords)
    $ow = @($observedWords)
    if ($pw.Count -eq 0) { return 0.0 }
    $W = 6
    $i = 0; $j = 0; $hit = 0
    while ($i -lt $pw.Count -and $j -lt $ow.Count) {
        if ($ow[$j] -ceq $pw[$i]) { $i++; $j++; $hit++; continue }
        $found = -1
        for ($k = 1; $k -le $W -and ($j + $k) -lt $ow.Count; $k++) {
            if ($ow[$j + $k] -ceq $pw[$i]) { $found = $j + $k; break }
        }
        if ($found -ge 0) { $j = $found + 1; $i++; $hit++ }   # junk in the read-back
        else { $i++ }                                          # payload word was rendered away
    }
    return ($hit / $pw.Count)
}

# The four rules, applied to one candidate string: the text we are asking to attribute to the
# paste. Factored out because it is now applied to TWO candidates - the delta when the paste
# appended, and the whole read-back when the composer's prior contents vanished (an empty
# composer showing its placeholder). Identical rules, so the fallback cannot be a weaker gate;
# $payload arrives already stripped of fence info-strings, with $pw its words.
function Test-DeltaDerives([string]$candidate, [string]$payload, $pw) {
    # (a) DERIVATION. Every word that appeared must have come from the payload, in order.
    # Rendering deletes words; it never invents or substitutes them. "xx/review" against the
    # payload "/review" fails here on the word "xx", and "send omega beta gamma" against
    # "send alpha beta gamma" fails on "omega" - neither of which any aggregate could see.
    # This is also what refuses a leftover placeholder: its words are not the payload's.
    $dw = @(Get-CompareWords $candidate)
    if (-not (Test-IsOrderedSubsetOf $dw $pw)) { return $false }

    # (b) COVERAGE. Enough of the payload has to be present. An UNCHANGED composer yields an
    # empty candidate and 0 coverage, and the allowance below is capped at floor(n/4) - strictly
    # less than n for every n - so an empty candidate can never clear it. That is what stops a
    # draft which merely happens to contain the payload's words from confirming a paste that
    # never happened.
    $coverage = Get-WordCoverage $pw $dw
    $missing  = $pw.Count - ($coverage * $pw.Count)
    # Cap the allowance at a QUARTER of the payload. At half, a two-word payload tolerated one
    # substituted word: "send nu" read back as "send bad" was Confirmed and would have been
    # submitted. A short button has no redundancy to spend, so it gets none.
    $allowedMissing = [Math]::Min(
        [Math]::Max($script:MaxMissingWords, $pw.Count * $script:MaxMissingFraction),
        [Math]::Floor($pw.Count / 4))
    if ($missing -gt $allowedMissing) { return $false }

    # (c) SYMBOLS, by the same ordered-subset rule. Words alone leave punctuation, symbols and
    # emoji entirely unchecked: "gennemgaa min kode" read back as
    # "gennemgaa min kode !!! ??? ---> @@@ ***" has a perfectly derived word sequence. Markdown
    # rendering only DELETES symbols (backticks, asterisks), and a subset check permits deletion
    # freely - which is why a fenced or bold button still confirms.
    if (-not (Test-IsOrderedSubsetOf (Get-CompareSymbols $candidate) (Get-CompareSymbols $payload))) { return $false }

    # (e) INTERLEAVING. (a) and (c) walk two INDEPENDENT sequences, so a read-back can satisfy
    # both while ordering the symbols differently against the words - see Get-CompareTokens for
    # the three measured cases that were Confirmed under (a)+(c) alone. One combined stream pins
    # the relative order too. (a) and (c) are implied by this and are kept because they name which
    # class failed, which is what makes a refusal diagnosable.
    #
    # NOT FIXED HERE, deliberately: CASE. Get-CompareWords lowercases, so a read-back differing
    # only in case ("continue" read back as "CONTINUE") derives cleanly and is Confirmed. Making
    # derivation case-exact would be a one-word change, and it is NOT worth it: the read-back is
    # produced by the app RENDERING our own payload, so nothing but the payload can supply those
    # letters, and the worst outcome is sending the button's own text in the wrong case - not a
    # leak, since no foreign content can enter through a subset check. Against that, UIA exposes
    # STYLED text, and a heading or a button label rendered through a CSS text-transform would
    # come back recased through no fault of ours; making case strict would then refuse every such
    # button - the total-loss-of-function regression this file has already shipped three times.
    # Confirming that premise either way needs typing into the live app, which cannot be done
    # here. An unverifiable tightening against an unexploitable weakness is the wrong trade.
    if (-not (Test-IsOrderedSubsetOf (Get-CompareTokens $candidate) (Get-CompareTokens $payload))) { return $false }

    # (d) SIZE, candidate against payload, with NO margin. Rendering only ever deletes, so what
    # landed cannot legitimately be larger than what we sent in either character class. The
    # 2-character rounding margin this replaced is exactly how "xx/review" got in.
    $payAlnum = Get-AlnumLength $payload
    $paySym   = Get-NonAlnumLength $payload
    if (($payAlnum + $paySym) -le 0) { return $false }
    $delAlnum = Get-AlnumLength $candidate
    if ($delAlnum -gt $payAlnum) { return $false }
    if ((Get-NonAlnumLength $candidate) -gt $paySym) { return $false }
    # ...and a floor, so a paste that landed only fractionally is not confirmed on the strength
    # of a few surviving words.
    if ($delAlnum -lt ($payAlnum * $script:MinSizeFraction)) { return $false }
    return $true
}

function Test-PasteLanded([string]$baseline, [string]$payload, [string]$observed) {
    # Strip the fence info-strings ONCE and measure everything against the result. Stripping them
    # for the word count but not for the size count made it worse, not better: `powershell` and
    # `json` still inflated the expected length, the rendered read-back fell under MinSizeFraction
    # and a four-fence button was refused on size instead of on words. The baseline is itself a
    # read-back, so it is already rendered and has no fences to strip.
    $payload = Remove-FenceInfoStrings $payload
    $pw = @(Get-CompareWords $payload)
    if ($pw.Count -eq 0) { return $false }

    # --- Decide WHAT to attribute to the paste, then judge it. ---
    # If the read-back starts with the baseline, the paste appended and only the DELTA is ours.
    # If it does not, the composer's prior contents are gone - which is what an empty composer
    # showing its placeholder does the instant the paste lands - so the WHOLE read-back has to be
    # ours, judged by the same rules. See the long note above for why this cannot rescue a paste
    # that never happened: when nothing lands, observed IS baseline and the prefix check passes.
    $baseCore = Get-ComposerCore $baseline
    $obsCore  = Get-ComposerCore $observed
    $candidate = if ($obsCore.StartsWith($baseCore, [StringComparison]::Ordinal)) {
        $obsCore.Substring($baseCore.Length)
    } else {
        $obsCore
    }
    # Deliberately ONE attempt. Trying the delta and then falling back to the whole read-back
    # when the delta is rejected would let a draft that already contains the payload's words
    # confirm a paste that never happened - defect 3, straight back in.
    return (Test-DeltaDerives ([string]$candidate) $payload $pw)
}

# Wait until the composer holds the baseline plus our payload, judged by whether the text the
# paste ADDED derives from the payload (see Test-PasteLanded above for why text equality cannot
# work here, and why aggregates over the whole read-back could not either).
#
# Ctrl+V is asynchronous: the keystroke is queued and the app reads the clipboard later. If the
# clipboard is restored before that read, the app pastes the USER'S clipboard instead - the
# wrong message, and their copied data leaked into an AI conversation. A fixed delay cannot
# make that safe; only observing the result can.
#
# Returns: 'Confirmed'    - the composer holds baseline+payload. Safe to restore and submit.
#          'Mismatch'     - readable, but the content is not what we intended. Something else
#                           landed (e.g. a stale clipboard). FAIL CLOSED.
#          'Unverifiable' - the composer exposed no readable text at all. We do not know.
#
# Working on the DELTA is what makes this stricter than "contains the payload". A bare
# containment probe passes when a stale clipboard is pasted ALONGSIDE our text, and - worse - it
# passes when NOTHING was pasted and the user's own draft merely resembles the payload. Both are
# precisely the leaks this function exists to stop.
function Wait-PasteLanded($el, $baseline, [string]$payload, [int]$timeoutMs = 1200) {
    # The baseline is passed through as-is; Test-PasteLanded normalises it. An "empty" Chromium
    # composer does not read as "" - it reads as "\n" - and a draft reads as "draft\n", so the
    # trailing terminator has to come off both sides before the prefix check, or every click with
    # a draft in the box is refused. (An earlier version CONCATENATED baseline+payload and
    # compared, which put that terminator in the middle of the expected string; the empty case
    # only passed because Trim() happened to eat both newlines.)
    #
    # AN UNREADABLE BASELINE IS NOT AN EMPTY ONE. THIS REOPENED THE "confirm a paste that never
    # happened" DEFECT, TWICE FIXED, AND IT WAS MEASURED THROUGH THIS SEAM:
    #
    #   {"baseline":null,"payload":"/review","observed":"/review\n"}  ->  Confirmed
    #
    # Get-ComposerText documents $null as a REAL return - "unknown", never "empty". But this line
    # used to be a bare `$base = [string]$baseline`, and `[string]$null` is ''. EVERY string starts
    # with '', so the prefix check passed trivially, the delta became the WHOLE read-back, and the
    # comparator then judged the user's own untouched draft as if the paste had produced it.
    #
    # The sequence that makes it dangerous: the composer already holds `/review`; the baseline read
    # fails transiently (UIA is flaky under load); the paste never lands; a later read succeeds; the
    # panel confirms and Enter submits the USER'S OWN DRAFT. That is exactly defect 3 - a paste that
    # never happened being confirmed - arriving through the one input the delta logic cannot see.
    #
    # There is no recovery to attempt: the baseline had to be captured BEFORE the clipboard was
    # touched, and once the paste has been sent we can never learn what was in the box beforehand.
    # So the delta is UNKNOWABLE for this send, and the only honest verdict is 'Unverifiable' - not
    # 'Mismatch', which would tell the user to go inspect the box for contamination we never
    # detected. Both fail closed identically at the call site; only the message differs.
    $baselineReadable = ($null -ne $baseline)
    $base = [string]$baseline
    # A payload with no words at all can never be verified: coverage is undefined and the poll
    # would otherwise confirm a paste that never happened, then submit whatever the user already
    # had in the box. Refuse instead.
    if ((Get-CompareWords $payload).Count -eq 0) { return 'Mismatch' }
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    $sawText = $false
    while ((Get-Date) -lt $deadline) {
        $now = Get-ComposerText $el
        if ($null -ne $now) {
            $sawText = $true
            # Test-PasteLanded takes [string]$baseline and so CANNOT tell $null from '' - by the
            # time it is called the distinction is already lost. The gate therefore has to be
            # here, in the one function that still holds the unerased value.
            if ($baselineReadable -and (Test-PasteLanded $base $payload ([string]$now))) { return 'Confirmed' }
        }
        Start-Sleep -Milliseconds 15
    }
    # Deliberately AFTER the loop, never before it. Short-circuiting on an unreadable baseline
    # would return instantly, and the caller's `finally` restores the user's clipboard the moment
    # this returns - so the app's asynchronous read of Ctrl+V would find THEIR clipboard and paste
    # that instead. We cannot verify this send, but we must still hold the clipboard for the full
    # budget while the paste we already sent settles. (Pinned by the F15 structural test.)
    if (-not $baselineReadable) { return 'Unverifiable' }
    if ($sawText) { return 'Mismatch' }
    return 'Unverifiable'
}

# Test seam. Wait-PasteLanded is the whole safety decision, and grepping the source for its
# shape proved almost worthless: six of nine injected defects survived, including one that
# reinstated the leak. Driving the real function with a stubbed composer reader exercises the
# actual state machine. -PasteProbe takes a JSON file {baseline, payload, observed} where
# `observed` is what the composer will report, and prints the resulting state.
function Invoke-PasteProbe([string]$jsonPath) {
    $c = [IO.File]::ReadAllText($jsonPath) | ConvertFrom-Json
    $script:probeObserved = $c.observed          # $null in JSON => unreadable composer
    # Shadow the UIA reader for the duration of the probe.
    function script:Get-ComposerText($el) { $script:probeObserved }
    $base = if ($null -eq $c.baseline) { $null } else { [string]$c.baseline }
    # Emit the elapsed time alongside the state, measured INSIDE this process. Timing it from
    # the caller measured powershell.exe startup (~1.5s, +/-200ms) instead of the poll, which
    # made the "does it actually wait?" test both vacuous and, once differential, flaky.
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $state = Wait-PasteLanded $null $base ([string]$c.payload) 120
    $sw.Stop()
    [Console]::Out.Write("$state|$($sw.ElapsedMilliseconds)")
    exit 0
}

# Runs here, not at the top of the file: it needs Wait-PasteLanded to be defined. The form and
# controls above have been CONSTRUCTED by this point but none has been shown, and this exits
# before the message loop, so nothing appears on screen and nothing takes focus. (It is also
# before Write-InstallMarker, which is why that guard does not need to list -PasteProbe - move
# either one and that stops being true.)
if (-not [string]::IsNullOrEmpty($PasteProbe)) { Invoke-PasteProbe $PasteProbe }

# WHY THIS NEEDS A MAXIMUM, NOT JUST A MINIMUM. This used to pick the best-scoring composer above
# the strip with NO bound on how far away "best" could be, and no check that the composer had
# anything to do with this strip. That is a wrong-chat hazard as soon as the strip's own composer
# dies:
#
#   Chats A and B side by side; B has a mirror strip. B closes, so the element that strip is bound
#   to dies. Before the next UIA refresh tears the strip down, its button is clicked. The bound
#   element fails, Test-CanGuessFrom permits the geometric fallback (a mirror IS a row strip), and
#   with A the only surviving candidate above the strip it wins by default however far away it is.
#   THE PROMPT GOES TO CHAT A.
#
# The fix is to encode the model the guess already claims to have, instead of only half of it. A
# strip is not merely "above some composer", it is DOCKED TO ITS OWN: the tick places it at
# $startX = $pane.DockX + gap with its travel clamped to $pane.Cx .. $pane.Cx + $pane.Cw, and at
# $my = $pane.DockY - height/2. So by construction the strip's centre X lies INSIDE its own
# composer's horizontal span, and its top sits within half a strip of that composer's bottom edge.
#
# HORIZONTAL CONTAINMENT IS THE LOAD-BEARING TEST, and it is the one that had to be added: in a
# side-by-side layout both composers sit at the SAME height, so no vertical bound can separate
# them - but their X spans are disjoint, so A's composer simply is not a candidate for B's strip.
# The vertical bound then covers the stacked layout, where the X spans do overlap but a foreign
# composer is a whole pane away rather than docked.
#
# Both are derived from the dock geometry rather than tuned, and they can only ever REMOVE
# candidates from a fallback that is already the unusual path (the bound element normally works).
# The caller fails closed and tells the user when nothing qualifies, which is the correct outcome:
# refusing to send beats sending to someone else's conversation.
#
# Kept as a SEPARATE PURE FUNCTION for the same reason Test-CanGuessFrom is: inline inside
# Focus-ChatInput it could only ever be checked by reading the source or by driving live UIA,
# and a source-shape test cannot tell a correct predicate from a broken one. As a function its
# VALUE is asserted directly for the side-by-side, stacked and legitimate-dock layouts.
# Fails CLOSED: a composer that is not positively identified as docked to this strip is rejected.
function Test-ComposerDockedTo($c, $stripCenterX, $stripTopY, $stripHeight = 0) {
    if (-not $c) { return $false }
    $bottom = $c.Y + $c.H
    if ($bottom -gt ($stripTopY + (SW 10))) { return $false }   # composer must be above the strip
    # A composer this strip could be docked to is no further above it than the strip's own
    # height plus a margin. This is what separates the STACKED layout, where the X spans overlap
    # but a foreign composer is a whole pane away.
    if (($stripTopY - $bottom) -gt ([double]$stripHeight + (SW 40))) { return $false }
    # IDENTITY, and the load-bearing half. The tick clamps a strip's travel to its own composer's
    # X span, so the strip's centre falls inside that span by construction. In a SIDE-BY-SIDE
    # layout both composers sit at the same height - no vertical test can separate them - but
    # their X spans are disjoint, so the neighbour is rejected outright instead of winning on
    # distance because it happened to be the only candidate left.
    if ($stripCenterX -lt ($c.X - (SW 8))) { return $false }
    if ($stripCenterX -gt ($c.X + $c.W + (SW 8))) { return $false }
    return $true
}

function Focus-ChatInput($stripCenterX, $stripTopY, $stripHeight = 0) {
    try {
        if ($script:target -eq [IntPtr]::Zero) { return }
        $root = [CkUia]::FromHandle($script:target)
        # Each strip docks just below its pane's composer, so the composer whose bottom sits
        # just above the strip (and nearest in X) is this pane's input. Focus it directly.
        $best = $null; $bestScore = [double]::MaxValue
        foreach ($c in (Get-Composers $root)) {
            if (-not (Test-ComposerDockedTo $c $stripCenterX $stripTopY $stripHeight)) { continue }
            $dx = [Math]::Abs(($c.X + $c.W / 2) - $stripCenterX)
            $dy = $stripTopY - ($c.Y + $c.H)
            $score = $dx + $dy
            if ($score -lt $bestScore) { $best = $c; $bestScore = $score }
        }
        if ($best) { $best.El.SetFocus(); return $best.El }
    } catch {}
    return $null
}

# Block until keyboard focus has ACTUALLY landed inside the given composer. SetFocus on a
# Chromium composer is asynchronous: typing straight after it sends the first characters to
# whichever chat was focused before, splitting one message across two chats. Polling the real
# focused element replaces the old fixed delay - it is both correct and snappier, since focus
# normally lands in ~20-40ms. Returns $false on timeout so the caller aborts instead of typing
# into the wrong chat. Focus often lands on an inner editable node, so a descendant whose rect
# sits inside the composer counts as focused.
#
# THE FIRST CLICK OF A SESSION USED TO FAIL, and the reason is that focus was REQUESTED once and
# then only WATCHED. When Claude is not yet the foreground window the SetFocus at the call site
# arrives while the app is still coming forward, and Chromium drops it - it never lands, nothing
# re-asks, and the wait burns its whole budget before the send is abandoned. So -Reassert re-asks
# every 300ms inside the SAME deadline, and the cold-activation budget is 2500ms rather than 800.
#
# -Reassert IS A SWITCH, NOT THE DEFAULT, and that is load-bearing. This same function is called
# a second time immediately before Enter to RE-VERIFY that focus is still in the composer we
# pasted into. A verification that calls SetFocus would MAKE its own answer true: it would drag
# focus back from wherever the user had moved it and then report success, defeating the one check
# that stops Enter submitting another chat's draft. Asking is for the activation call; the
# re-check only ever observes.
function Wait-ComposerFocus($composerEl, [int]$timeoutMs = 2500, [switch]$Reassert) {
    if (-not $composerEl) { return $false }
    try { $cr = $composerEl.CurrentRect() } catch { return $false }
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    # First re-ask is one interval in, not immediately: the caller has just asked once, and
    # asking twice in the same millisecond would only cost a UIA round-trip.
    $nextAsk = (Get-Date).AddMilliseconds(300)
    while ((Get-Date) -lt $deadline) {
        # Its OWN try, outside the observation below. Folded into that one, a throw from the
        # focused-element read (routine: UIA elements die when a pane re-mounts) would skip the
        # re-ask for the rest of the budget, which is the exact failure being fixed.
        if ($Reassert -and (Get-Date) -ge $nextAsk) {
            try { $composerEl.SetFocus() } catch {}
            $nextAsk = (Get-Date).AddMilliseconds(300)
        }
        try {
            $f = [CkUia]::Focused()
            if ($f) {
                if ([CkUia]::Same($f, $composerEl)) { return $true }
                $fr = $f.CurrentRect()
                if ($fr.Width -gt 0 -and $fr.Height -gt 0 -and
                    $fr.X -ge ($cr.X - 4) -and $fr.Y -ge ($cr.Y - 4) -and
                    ($fr.X + $fr.Width) -le ($cr.X + $cr.Width + 4) -and
                    ($fr.Y + $fr.Height) -le ($cr.Y + $cr.Height + 4)) { return $true }
            }
        } catch {}
        Start-Sleep -Milliseconds 12
    }
    return $false
}

# =====================================================================================
# THE CLIPBOARD LEASE
# =====================================================================================
# Ctrl+V is ASYNCHRONOUS. SendWait('^v') queues a keystroke; the app reads the clipboard when it
# gets round to it, which under load is long after we have stopped looking. Wait-PasteLanded gives
# that read 1200ms to show up in the composer, and the `finally` that followed it restored the
# user's clipboard the instant the wait returned - CONFIRMED OR NOT. So the live leak was:
#
#   user has an image on the clipboard -> we set the button text and send ^v -> the app is busy and
#   has not read after 1200ms -> the verification returns Mismatch/Unverifiable -> the restore puts
#   the IMAGE back -> the still-pending paste now reads the image and attaches it to the chat.
#
# Failing closed does not help. Nothing is submitted, but THE LEAK IS THE PASTE ITSELF: by the time
# we could refuse, the user's data has already been handed to the app.
#
# A LONGER DELAY IS NOT THE FIX. A fixed 6s wait was proposed and it is the wrong shape twice over:
# it cannot PROVE the pending read has happened (it is the same bet, at longer odds), and a second
# click inside it snapshots the FIRST button's payload as though it were the user's clipboard and
# restores that later - destroying the real backup. Time is not evidence.
#
# Only ONE observation proves the app has already read the clipboard: our text appearing in the
# composer. So the restore is gated on evidence, not on a deadline, and the window in which we hold
# the user's clipboard is called a LEASE.
#
# RELEASE CONDITIONS, and why these three and no others:
#
#   1. CONFIRMED - our payload was observed in the composer. The read has demonstrably happened, so
#      no pending read can deliver anything, and the backup goes straight back. This is the
#      overwhelmingly common path and it is unchanged from before: restore immediately, exactly once.
#
#   2. THE PAYLOAD IS NO LONGER ON THE CLIPBOARD (the sequence number moved). Someone else - most
#      often the user pressing Ctrl+C - now owns the clipboard. A pending paste can no longer
#      deliver OUR data, and it certainly must not deliver the stale backup, so the lease is DROPPED
#      WITHOUT RESTORING. Writing the backup here would clobber the thing the user just copied,
#      which is the same class of harm we are preventing. This is also the user's escape hatch: they
#      take their clipboard back by using it.
#
#   3. THE TARGET PROCESS IS GONE. A process that has exited has no pending message queue, so the
#      read can never happen. Restoring is then provably safe.
#
#   4. NOTHING WAS EVER SENT. If the SendWait('^v') did not run (the clipboard write threw first),
#      there is no queued read at all, so there is nothing to wait for. This is evidence, not a
#      timer: it is knowledge about our own actions.
#
# AND WHAT IF THE APP NEVER READS IT? Then the lease never releases, and that is the correct
# answer rather than a gap. Restoring on ANY deadline is precisely the bug. What we hold in the
# meantime is the BUTTON'S OWN TEXT - standing prompt text the user configured, not a secret - and
# what we withhold is the convenience of getting their clipboard back automatically. That cost is
# real, so it is made VISIBLE (the tick re-shows the warning while a lease is open) rather than
# silent, and condition 2 lets the user end it in one keystroke by copying anything at all.
#
# A SECOND CLICK DURING A LEASE IS REFUSED, NOT QUEUED. Queueing is what destroys the backup: the
# second click's snapshot would capture button one's payload as "the user's clipboard". Refusal
# keeps the one true backup intact, and it is visible - the user is told why.
#
# THE LEASE DOES NOT SURVIVE A PANEL RESTART, DELIBERATELY. Persisting it would mean writing the
# user's clipboard - which may be exactly the image or password this bug leaks - to disk, where it
# would outlive the only process that could ever put it back. That is a worse leak than the one
# being fixed. So a lease lost to a crash leaves the button's own text on the clipboard: the
# fail-safe direction, because the data stranded there is ours and not theirs.
$script:clipLease = $null
$script:leaseNagAt = Get-Date '2000-01-01'
$script:leaseSweptAt = Get-Date '2000-01-01'

# THE ONE DECISION, and it is pure so it can be tested without a clipboard anywhere near it.
# Both the end of a send and the per-tick sweep ask exactly this question.
#   $pasteSent     - did we actually synthesise ^v? If not, no read can be pending (condition 4).
#   $confirmed     - has our text been OBSERVED in the composer? Proof of the read (condition 1).
#   $clipboardOurs - is our payload still what the clipboard holds? (condition 2, inverted).
#   $targetAlive   - does the process we pasted into still exist? (condition 3, inverted).
# ORDER IS LOAD-BEARING: 'Drop' is tested first, because once the clipboard belongs to someone
# else, restoring a stale backup over it is a write we have no right to make - even on the
# confirmed path, where the restore would otherwise be unconditional.
# The verdict, as a BOOLEAN, for the clipboard decision only. It is a function rather than an
# inline comparison at the call site for two reasons the test suite enforces: no assignment may
# carry the 'Confirmed' literal (a second variable standing in for the verdict is how a weaker
# route to it was introduced once), and the fail-closed region is located by the FIRST
# occurrence of the positive dominator's own header text, so a second copy of that header - even
# an inline one in the finally, even one inside a comment - would silently move the region the
# suite scans for stray keystrokes. There must be exactly one, and it is the submit gate.
# -ceq: -eq is case-insensitive, and a state spelled 'confirmed' must not license a restore.
function Test-PasteConfirmed([string]$pasteState) {
    return ($pasteState -ceq 'Confirmed')
}

function Get-ClipboardLeaseAction([bool]$pasteSent, [bool]$confirmed, [bool]$clipboardOurs, [bool]$targetAlive) {
    if (-not $clipboardOurs) { return 'Drop' }
    if ($confirmed)          { return 'Restore' }
    if (-not $pasteSent)     { return 'Restore' }
    if (-not $targetAlive)   { return 'Restore' }
    return 'Hold'
}

# Apply that decision. $restore is a CALLBACK, not a clipboard write, so the whole lifecycle is
# testable without touching the real clipboard - which is the very resource this bug is about.
# It is invoked with the backup and AT MOST ONCE per lease: the $lease.Restored latch is what
# stops a Confirmed restore and a later sweep from both firing, and stops a restore from ever
# racing the refusal that protects the backup.
function Resolve-ClipboardLease($lease, [bool]$confirmed, [bool]$clipboardOurs, [bool]$targetAlive, [scriptblock]$restore) {
    if (-not $lease) { return 'None' }
    $action = Get-ClipboardLeaseAction ([bool]$lease.PasteSent) $confirmed $clipboardOurs $targetAlive
    if ($action -ceq 'Restore' -and -not $lease.Restored) {
        $lease.Restored = $true
        if ($restore) { & $restore $lease.Backup }
    }
    # -cne, not -ne: -eq/-ne are case-insensitive in PowerShell, and this decides whether the
    # user's clipboard stays hostage.
    if ($action -cne 'Hold') { $script:clipLease = $null } else { $script:clipLease = $lease }
    return $action
}

# THE COMMAND PALETTE SWALLOWS THE FIRST ENTER.
# A payload that starts with "/" opens the app's command palette as it lands. The first Enter then
# picks the highlighted palette entry instead of submitting, so the text stays in the composer and
# the button reads as one that did nothing.
#
# The obvious fix - "press Enter again if the composer emptied" - is BOTH INVERTED AND UNSAFE. It
# is inverted because in the swallowed case the composer does NOT empty; emptying is what SUCCESS
# looks like. And it is unsafe because "empty" says nothing about WHERE the caret is, so a second
# blind Enter can submit a different chat's draft.
#
# The only condition that licenses a second press is POSITIVE EVIDENCE THAT THE FIRST ONE DID
# NOTHING: the composer still holds baseline+payload, judged by the very same comparator that
# returned 'Confirmed' in the first place. That single fact rules out every way a retry could
# double-send:
#   - the first Enter DID submit -> the composer now reads as its placeholder, not as our text ->
#     no retry;
#   - the palette replaced our text with some other command -> not our text -> no retry;
#   - the user typed after the paste -> not our text any more -> no retry;
#   - the composer became unreadable -> we know nothing -> no retry (fail closed).
#
# It must hold for the WHOLE budget, not merely at one instant: a submit is asynchronous too, and
# sampling once immediately after the keystroke would see the pre-submit state and retry into a
# message that was already on its way. So this returns $true only if every sample across the budget
# still showed our text.
#
# The keystroke itself is NOT duplicated. There is exactly one SendWait('{ENTER}') call site in
# this file and the retry re-enters it through a loop, so the two-keystroke ceiling is unchanged -
# and the caller re-verifies the target and the focused composer before the second pass, so the
# second press is bound by the same dominators as the first.
function Wait-EnterSwallowed($el, $baseline, [string]$payload, [int]$timeoutMs = 400) {
    if ($null -eq $baseline) { return $false }   # unknown baseline => the delta is unknowable
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        $now = Get-ComposerText $el
        if ($null -eq $now) { return $false }
        if (-not (Test-PasteLanded ([string]$baseline) $payload ([string]$now))) { return $false }
        Start-Sleep -Milliseconds 25
    }
    return $true
}

# A SECOND CLICK DURING A LEASE IS REFUSED, NOT QUEUED, AND THAT IS A CORRECTNESS RULE RATHER
# THAN POLITENESS. What is on the clipboard while a lease is open is the PREVIOUS button's
# payload. A second send would snapshot that as "the user's clipboard", make it the backup, and
# restore it later - so the user's real clipboard would be discarded silently and permanently,
# with no way back. Refusing is what keeps the one true backup intact.
#
# A CALL, not an inline `if`, so the rule can be exercised directly: the test drives it with a
# lease in place and asserts both that the click is refused and that the backup object it is
# holding is the same object afterwards.
# Returns $true when the click must be abandoned.
function Test-SendBlockedByLease {
    if (-not $script:clipLease) { return $false }
    Write-CkLog 'Click refused: a clipboard lease from the previous send is still open'
    Show-SendWarning (L 'sendLeaseOpen')
    return $true
}

# An open lease is a COST - the user's clipboard is not theirs again yet - so it is repeated
# rather than announced once and forgotten. The interval is longer than the tip's own 8s lifetime
# so the warning pulses back into view instead of being permanently pinned, which is what people
# stop seeing. Pure, so the cadence is testable without a clock or a window.
function Test-LeaseNagDue([datetime]$lastNag, [datetime]$now, [int]$intervalSec = 9) {
    return (($now - $lastNag).TotalSeconds -ge $intervalSec)
}

# The per-tick sweep: re-ask the three release conditions against the world as it is now. This is
# what replaces the deadline the old `finally` used - the lease ends on evidence, whenever that
# evidence arrives, and not before.
function Update-ClipboardLease {
    $lease = $script:clipLease
    if (-not $lease) { return 'None' }
    # (2) Is our payload still what the clipboard holds? Asked FIRST because a 'Drop' must not
    # depend on anything we might fail to read below.
    $clipOurs = $true
    try {
        $seqNow = [CkWin]::GetClipboardSequenceNumber()
        $clipOurs = ($null -eq $lease.Seq -or $seqNow -eq $lease.Seq)
    } catch {}
    # (1) Has our text landed since? THE proof that the app has performed its read. Same
    # comparator as the original verification - a later confirmation is not a weaker one.
    $confirmed = $false
    if ($null -ne $lease.Baseline) {
        try {
            $seen = Get-ComposerText $lease.Composer
            if ($null -ne $seen) {
                $confirmed = Test-PasteLanded ([string]$lease.Baseline) ([string]$lease.Payload) ([string]$seen)
            }
        } catch {}
    }
    # (3) Is the process we pasted into still there? A process that has exited has no message
    # queue, so the pending read can never happen. On any doubt we assume it IS alive and hold.
    $alive = $true
    try { $alive = [bool](Get-Process -Id $lease.Pid -ErrorAction SilentlyContinue) } catch {}
    $act = Resolve-ClipboardLease $lease $confirmed $clipOurs $alive `
        { param($b) try { [System.Windows.Forms.Clipboard]::SetDataObject($b, $true) } catch {} }
    # -CaseSensitive: -eq is case-insensitive in PowerShell and these labels decide a clipboard write.
    switch -CaseSensitive ($act) {
        'Restore' {
            Write-CkLog 'Clipboard lease released; the previous clipboard has been restored'
            Show-SendWarning (L 'clipBack')
        }
        'Drop' {
            Write-CkLog 'Clipboard lease dropped: something else took the clipboard, so the old contents were NOT put back'
            Show-SendWarning (L 'clipDropped')
        }
        'Hold' {
            if (Test-LeaseNagDue $script:leaseNagAt (Get-Date)) {
                $script:leaseNagAt = Get-Date
                Show-SendWarning (L 'clipHeld')
            }
        }
    }
    return $act
}

$script:toggleState = @{}   # in-memory on/off state for toggle buttons (per panel run)
function Get-ButtonKey($b) { "$($b.label)|$($b.text)|$($b.chat)" }

# A toggle button's TRUE state. With "stateGlob" set, the filesystem is the truth
# (the button stays honest even when an agent/hook changes the state behind our back).
function Get-ToggleState($item) {
    if ($item.stateGlob) {
        try { return [bool](Test-Path ([Environment]::ExpandEnvironmentVariables([string]$item.stateGlob))) } catch { return $false }
    }
    return ($script:toggleState[(Get-ButtonKey $item)] -eq $true)
}

# Commit a toggle's on/off state to memory + every clone across all strips. Called immediately
# before the actual send so an aborted click never flips state (H7 - no residual desync window).
function Set-ToggleFace($item, [bool]$on) {
    $script:toggleState[(Get-ButtonKey $item)] = $on
    # "Every clone across all strips" must actually mean every strip: side bars and the open
    # flyout carry clones too, and a toggle clicked there did not repaint until the per-second
    # stateGlob sweep happened to catch it (and never, for a toggle with no stateGlob).
    # Same set the tick's hover sweep walks, so the two stay in step.
    $sweep = @($panel) + @($script:mirrors | ForEach-Object { $_.Panel }) + @($script:sideStrips | ForEach-Object { $_.Panel })
    if ($script:flyForm -and $script:flyForm.Visible) { $sweep += $script:flyForm }
    foreach ($pnl in $sweep) {
        foreach ($c in $pnl.Controls) {
            if ($c -is [PillButton] -and $c.Tag -and (Same-Button $c.Tag $item)) {
                $c.Toggled = $on
            }
        }
    }
}

function Invoke-PillClick($btn) {
    if ($script:sending) { return }   # guard against reentrancy while a send is in progress
    # A group button has nothing to send: it opens (or pins open) its flyout instead. Checked
    # before lastClickedBtn is set, so opening a group never re-points an abandoned-send warning
    # at the group instead of the button that actually failed.
    if ($btn.Tag -and $btn.Tag.__isGroup) { Show-GroupFlyout $btn $true; return }
    $script:lastClickedBtn = $btn     # so an abandoned send can warn next to the button clicked
    # REFUSED, NOT QUEUED, while a lease is open - see Test-SendBlockedByLease. Deliberately
    # BEFORE the confirm-arming and the toggle logic: a refused click must change nothing at all.
    if (Test-SendBlockedByLease) { return }
    # Shift-click = insert the text but do NOT press Enter, so it can be edited or extended
    # first. Read it up front: Shift may be released during the focus + paste round-trip.
    $holdShift = ([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) -ne 0
    if ($tipForm.Visible) { $tipForm.Hide() }
    try {
        $item = $btn.Tag
        # Two-click confirmation for destructive buttons (within 3 s).
        # Asymmetric for toggles: confirm gates switching ON only - disarming is never gated.
        $needConfirm = [bool]$item.confirm
        if ($item.toggle -and (Get-ToggleState $item)) { $needConfirm = $false }
        if ($needConfirm) {
            if ($script:armedBtn -ne $btn -or ((Get-Date) - $script:armedAt).TotalSeconds -gt 3) {
                if ($script:armedBtn) { Set-PillFace $script:armedBtn }
                $script:armedBtn = $btn
                $script:armedAt = Get-Date
                $btn.Font = $script:btnFont
                $btn.Text = L 'confirm'
                $btn.Width = Get-PillWidth $btn.Text
                return
            }
            $script:armedBtn = $null
            Set-PillFace $btn
        }
        # Work out what this click WOULD send, WITHOUT mutating state yet (H7: the toggle
        # flip must not happen if the send is aborted because Claude isn't foreground).
        $isToggle = [bool]$item.toggle
        $newOn = $null
        $textToSend = [string]$item.text
        if ($isToggle) {
            $newOn = -not (Get-ToggleState $item)
            $textToSend = if ($newOn) { if ($item.textOn) { [string]$item.textOn } else { [string]$item.text } }
                          else { [string]$item.textOff }
        }
        $script:sending = $true
        try {
            Start-Sleep -Milliseconds 40
            # Focus THIS pane's composer first. SetFocus on the composer pulls Claude forward and
            # puts the caret in the right box even if Claude was not the active window - so you can
            # click a button from another window. Then WAIT for focus to actually land in that
            # composer: a foreground check alone is not enough, because when Claude is already
            # foreground with another chat focused it passes instantly and the first characters
            # go to the wrong chat. Abort if focus never lands rather than type into the wrong box.
            # Resolve through the flyout redirect: a member button's own FindForm() is the
            # flyout window, which is bound to no pane and sits at coordinates that describe
            # no strip. $sf is used for the geometric fallback below, so it has to be the
            # owning STRIP, not the flyout.
            $sf = Resolve-StripForm $btn.FindForm()
            # Target the composer this strip is BOUND to. Geometric re-discovery is only a
            # fallback for a dead element - picking by nearest-rect can select the neighbouring
            # pane's composer in a tight grid and send the text to the wrong chat.
            $composerEl = $null
            $pane = Get-PaneForForm $sf
            if ($pane -and $pane.Composer) {
                try { $pane.Composer.SetFocus(); $composerEl = $pane.Composer }
                catch { $composerEl = $null }   # element died (pane closed/re-mounted)
            }
            if (-not $composerEl) {
                # The geometric fallback models ONE shape: a horizontal row strip docked just
                # below its own composer. It scores composers that sit ABOVE the strip. A
                # vertical side strip is anchored well above its composer, so that filter
                # rejects this pane's own composer and can instead match a NEIGHBOURING pane's
                # - i.e. the prompt would go to the wrong chat. Never guess from a side strip:
                # if its bound composer is gone, abandon the send and say so.
                # Kept as a CALL, not inlined: see Test-CanGuessFrom. The test suite pins both
                # that this call site delegates to it and what it returns for each strip kind.
                $canGuess = Test-CanGuessFrom $sf
                if ($canGuess) {
                    Write-CkLog 'Bound composer unavailable; falling back to geometric focus'
                    $composerEl = Focus-ChatInput ($sf.Left + $sf.Width / 2) $sf.Top $sf.Height
                    # The guess is bounded now (see Focus-ChatInput): a composer that is not
                    # docked to THIS strip is rejected rather than accepted on distance, so the
                    # guess can legitimately come back empty - e.g. this mirror's chat has closed
                    # and the surviving chat beside it belongs to someone else's conversation.
                    # Say so, rather than falling through to Wait-ComposerFocus($null) and
                    # aborting with nothing on screen to explain it.
                    if (-not $composerEl) {
                        Write-CkLog 'Send abandoned: no composer is docked to this strip'
                        Show-SendWarning (L 'sendNoPane')
                        return
                    }
                } else {
                    Write-CkLog 'Send abandoned: no composer bound to this strip and geometry cannot identify one safely'
                    Show-SendWarning (L 'sendNoPane')
                    return
                }
            }
            # -Reassert, and the long budget, are the FIRST-CLICK fix: see Wait-ComposerFocus.
            # The SetFocus above is a single request, and on a cold activation - Claude not yet
            # foreground - Chromium drops it while the window is still coming forward. Watching
            # alone then burns the whole budget and the send is abandoned, which is why the first
            # click of a session so often did nothing.
            if (-not (Wait-ComposerFocus $composerEl 2500 -Reassert)) {
                Write-CkLog 'Send aborted: focus never landed in this pane composer'
                return
            }
            if (-not (Test-TargetForeground)) { return }   # focus didn't reach Claude - don't type elsewhere
            # Toggle with nothing to send (off, no textOff): flip only, we're foreground.
            if ($isToggle -and [string]::IsNullOrEmpty($textToSend)) { Set-ToggleFace $item $newOn; return }

            # ALWAYS paste via the clipboard rather than typing: it lands instantly instead of
            # animating key-by-key, and it is ATOMIC - a focus change mid-send can no longer
            # split one message across two chats. There is no typing fallback: if the clipboard
            # is unavailable the send is ABANDONED and the user is told (see the top of file).
            # Re-check foreground BEFORE touching the clipboard so an aborted send never leaves
            # it clobbered, and restore it in finally so it survives an exception.
            if (-not (Test-TargetForeground)) { return }
            # A payload that is only whitespace can never be verified (it normalizes away),
            # and buttons.json is hand-editable, so this is reachable. Refuse it up front.
            if ([string]::IsNullOrWhiteSpace($textToSend)) {
                Write-CkLog 'Refusing a blank payload'
                Show-SendWarning (L 'sendBlank')   # the one abandoned path that was still silent
                return
            }
            # Baseline BEFORE the clipboard is touched, so we can prove afterwards that exactly
            # our payload was added and nothing else. $null means the composer is unreadable,
            # which is not the same as empty - see the Unverifiable branch below.
            $baseline = Get-ComposerText $composerEl
            # Initialised so an exception before the paste (e.g. another app holding the
            # clipboard open) is distinguishable from a paste that went wrong. Left $null it
            # fell to the Mismatch branch, which told the user to inspect a composer that
            # nothing had been written to.
            $pasteState = 'NotAttempted'
            # Tracked SEPARATELY from $pasteState, and that separation is the point. A throw
            # AFTER SendWait('^v') - Wait-PasteLanded touching a dead UIA element, say - leaves
            # $pasteState at 'NotAttempted' while a read is genuinely queued. Restoring on the
            # strength of the state alone would then hand the user's clipboard to that pending
            # read: the original bug, through the exception path. This records what WE did.
            $pasteSent = $false
            $backup = $null; $snapOk = $false
            try {
                $old = [System.Windows.Forms.Clipboard]::GetDataObject()
                $backup = New-Object System.Windows.Forms.DataObject
                if ($old) { foreach ($fmt in $old.GetFormats()) { try { $backup.SetData($fmt, $old.GetData($fmt)) } catch {} } }
                $snapOk = $true   # empty snapshot = "was empty"; restoring it re-empties correctly
            } catch { $snapOk = $false }
            $seqAfterSet = $null
            try {
                # Mark the payload so Windows keeps it OUT of clipboard history (Win+V) and out
                # of Cloud Clipboard sync. Button prompts are standing text the user never chose
                # to copy; without this every click is archived and may sync to their other
                # devices. Restoring the old clipboard does not remove a history entry.
                $dobj = New-Object System.Windows.Forms.DataObject
                $dobj.SetText(($textToSend -replace "`r`n", "`n"))
                foreach ($fmt in @('ExcludeClipboardContentFromMonitorProcessing',
                                   'CanIncludeInClipboardHistory', 'CanUploadToCloudClipboard')) {
                    try {
                        $ms = New-Object System.IO.MemoryStream
                        $ms.Write([byte[]]@(0, 0, 0, 0), 0, 4)
                        $dobj.SetData($fmt, $ms)
                    } catch {}
                }
                [System.Windows.Forms.Clipboard]::SetDataObject($dobj, $true)
                $seqAfterSet = [CkWin]::GetClipboardSequenceNumber()
                [System.Windows.Forms.SendKeys]::SendWait('^v')
                $pasteSent = $true   # a read is now QUEUED; see the lease note above
                # Do not restore the clipboard until the payload is OBSERVED in the composer.
                # The finally block below runs straight after this, so this wait is the only
                # thing standing between our paste and the user's clipboard going back.
                # Always wait, even when the composer is unreadable. Short-circuiting to
                # 'Unverifiable' meant the restore in the finally below ran with NO delay at
                # all - strictly worse than the fixed 90ms it replaced, on the one path where
                # we cannot see what happened. Wait-PasteLanded polls for its full timeout and
                # returns 'Unverifiable' by itself when nothing is readable.
                $pasteState = Wait-PasteLanded $composerEl $baseline $textToSend
            } catch {
                Write-CkLog "Clipboard unavailable; nothing was pasted or sent: $($_.Exception.Message)"
            } finally {
                # THE LEASE, not a timer. This block used to restore the user's clipboard the
                # instant Wait-PasteLanded returned, confirmed or not - and an unconfirmed return
                # means the app's asynchronous read has NOT happened yet, so the restore fed their
                # own data to the pending paste. That is the live leak. See the long note above
                # Get-ClipboardLeaseAction for why only a Confirmed observation licenses a restore
                # and why no length of delay can substitute for it.
                #
                # If the snapshot itself failed there is nothing to restore and nothing to hold:
                # our text simply stays on the clipboard, as before.
                if ($snapOk) {
                    # M1: still true, and now the FIRST thing asked. If another app wrote to the
                    # clipboard meanwhile, ours is gone and the backup is stale - restoring it
                    # would clobber their copy, so the lease is dropped instead.
                    $seqNow = [CkWin]::GetClipboardSequenceNumber()
                    $clipOurs = ($null -eq $seqAfterSet -or $seqNow -eq $seqAfterSet)
                    $lease = @{
                        Backup    = $backup
                        Seq       = $seqAfterSet
                        Composer  = $composerEl
                        Baseline  = $baseline
                        Payload   = $textToSend
                        Pid       = $script:targetPid
                        PasteSent = $pasteSent
                        OpenedAt  = Get-Date
                        Restored  = $false
                    }
                    # A CALL, not `$x = ($pasteState -ceq 'Confirmed')` and not an inline `if`.
                    # The suite forbids any assignment carrying that literal - a second variable
                    # standing in for the verdict is exactly how the old `$pasted = ...` shape
                    # let a weaker route to "confirmed" be introduced - and it locates the
                    # fail-closed region by the first occurrence of the dominator's header text,
                    # which an inline copy here would silently move. The submit dominator below
                    # still reads $pasteState directly; this reaches only the clipboard.
                    $act = Resolve-ClipboardLease $lease (Test-PasteConfirmed $pasteState) $clipOurs $true `
                        { param($b) try { [System.Windows.Forms.Clipboard]::SetDataObject($b, $true) } catch {} }
                    if ($act -ceq 'Drop') {
                        Write-CkLog 'Clipboard changed by another app mid-send; left it alone'
                    } elseif ($act -ceq 'Hold') {
                        # Deliberately loud. An open lease means the user's clipboard is not
                        # theirs again yet, and that cost must be visible rather than silent.
                        # The nag clock starts NOW rather than firing here: the fail-closed branch
                        # below is about to show its own warning for this same click, and two tips
                        # in the same instant means the second silently replaces the first. The
                        # tick takes over once that one has had its say (see Test-LeaseNagDue).
                        Write-CkLog 'Paste unconfirmed; HOLDING the clipboard lease until the paste is observed or the app is gone'
                        $script:leaseNagAt = Get-Date
                    }
                }
            }
            # FAIL CLOSED. Do not type, do not press Enter, do not undo, do not clear.
            #
            # The old code typed the correct text whenever the paste could not be confirmed -
            # and THAT is what turned a detected problem into a sent one. If a stale clipboard
            # had landed in the box, typing appended the right text underneath it and Enter
            # shipped both, leaking whatever the user had copied into the conversation.
            #
            # Undo is not an option either: if the user typed after the bad paste, Ctrl+Z takes
            # THEIR text, and no amount of checking afterwards can give it back.
            #
            # So we leave the composer exactly as it is. Whatever is in there stays visible and
            # unsent, and the user decides. That is the only outcome that cannot lose their
            # data or say something on their behalf.
            #
            # SHAPE MATTERS, not just the condition. This used to be a NEGATIVE guard
            # (`if (-not $pasted) { warn; return }`) with the submit below it, and the tests only
            # asserted that the assignment `$pasted = ($pasteState -eq 'Confirmed')` existed
            # somewhere in the file. Nothing pinned the POSITION of the submit in the control
            # flow, so moving the Start-Sleep/Test-TargetForeground/SendWait('{ENTER}') block up
            # to just after that assignment - above the guard - passed all 332 tests while a
            # Mismatch pressed Enter anyway. That is the precise leak this whole path exists to
            # prevent, reinstated with a green suite. Verified, not theorised.
            #
            # So confirmation is now a POSITIVE STRUCTURAL DOMINATOR: Enter lives inside
            # `if ($pasteState -ceq 'Confirmed')` and nowhere else. There is no guard to hop
            # over, and the test asserts the ancestor `if` in the AST with its condition matched
            # EXACTLY - so `-or` cannot be added to weaken it, and the check cannot be satisfied
            # by a line that merely exists elsewhere.
            #
            # -ceq, not -eq: -eq is case-insensitive in PowerShell, so a state spelled
            # 'confirmed' would satisfy it. The states are internal, but an exact-text AST
            # assertion is only worth having if the operator it pins is the strict one.
            if ($pasteState -ceq 'Confirmed') {
                # F4: flip the toggle only once the text is actually delivered. Flipping before
                # the send left it inverted with nothing sent whenever the paste threw and the
                # typing fallback then aborted on the foreground re-check. On a Shift-click the
                # command is only parked in the box, not run, so the state must not flip either.
                if ($isToggle -and -not $holdShift) { Set-ToggleFace $item $newOn }
                # Per-chat buttons never auto-send: the user must see the text before Enter.
                # Shift-click suppresses the send too, leaving the text ready to edit.
                if ($item.submit -and -not $item.chat -and -not $holdShift) {
                    Start-Sleep -Milliseconds 90
                    if (-not (Test-TargetForeground)) { return }
                    # RE-VERIFY THE FIELD, NOT JUST THE APP. Test-TargetForeground asks whether
                    # Claude is the foreground WINDOW; it says nothing about which control has
                    # keyboard focus inside it. Between the paste and here we have waited for the
                    # paste to be observed and then slept 90ms, and in that window focus can have
                    # moved to another pane's composer - the user clicking, or Claude itself
                    # moving focus on a re-render. Enter goes wherever focus IS, so pressing it
                    # blind can submit a DIFFERENT chat's box: their half-written draft, sent to
                    # a conversation we never verified anything about.
                    #
                    # Short budget on purpose: focus is already supposed to be here, so this
                    # confirms rather than waits for it, and a stalled UIA must not hold the
                    # send open. Failing closed leaves the verified payload sitting in the right
                    # composer, unsent - the user presses Enter themselves.
                    # POSITIVE DOMINATOR, not a negative guard, for the same reason the
                    # 'Confirmed' check is one: a `if (-not ...) { return }` above the keystroke
                    # can be hopped by moving the keystroke above it, and that exact mutation
                    # once passed the whole suite while a Mismatch pressed Enter. Enter lives
                    # INSIDE the focus check and nowhere else.
                    #
                    # THE LOOP IS THE COMMAND-PALETTE RETRY, and it is a loop precisely so that
                    # the retry cannot become a second keystroke in the source. There is still
                    # exactly one SendWait('{ENTER}') call site in this file; a second pass
                    # re-enters it, which means it re-enters BOTH dominators too - the focus
                    # re-check runs again before the second press, so the retry cannot land in a
                    # chat we have not just re-verified. At most two passes, ever.
                    $enterPresses = 0
                    $pressAgain = $true
                    while ($pressAgain -and $enterPresses -lt 2) {
                        $pressAgain = $false
                        if (Wait-ComposerFocus $composerEl 250) {
                            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
                            $enterPresses++
                            # Retry ONLY on positive evidence that the press did nothing: the
                            # composer still holds baseline+payload throughout the settle budget,
                            # judged by the comparator that returned 'Confirmed'. Anything else -
                            # submitted, replaced, edited, unreadable - stops here. Re-check the
                            # foreground too: a retry is a fresh keystroke and gets a fresh gate.
                            if ($enterPresses -lt 2 -and
                                (Wait-EnterSwallowed $composerEl $baseline $textToSend) -and
                                (Test-TargetForeground)) {
                                Write-CkLog 'The first Enter was swallowed (command palette); pressing once more'
                                $pressAgain = $true
                            }
                        } else {
                            # Only for the FIRST press. Losing focus before a RETRY is not a
                            # failure to report - the text is already where it belongs and the
                            # user has moved on.
                            if ($enterPresses -eq 0) {
                                Write-CkLog 'Focus left the composer before Enter; pasted text left unsent'
                                Show-SendWarning (L 'sendFocusLost')
                            }
                        }
                    }
                }
                return
            }
            if ($pasteState -ceq 'NotAttempted') {
                # Nothing was ever pasted, so telling the user to inspect the box for
                # contamination would send them hunting for something that cannot be there.
                Write-CkLog 'Clipboard was unavailable; nothing was pasted or sent'
                Show-SendWarning (L 'sendNoClipboard')
            } elseif ($pasteState -ceq 'Unverifiable') {
                Write-CkLog 'Paste could not be verified (composer text unreadable); not sending'
                Show-SendWarning (L 'sendUnverified')
            } else {
                Write-CkLog 'Paste did not land as expected; composer left untouched and NOT sent'
                Show-SendWarning (L 'sendMismatch')
            }
            return
        } finally {
            $script:sending = $false
        }
    } catch { $script:sending = $false; Write-CkLog "Click error: $($_.Exception.Message)" }
}

# Mirror strips: one extra strip per additional chat pane in side-by-side/grid view
$script:mirrors = @()

# ---------- Vertical side bars ----------
# One strip per pane per side, in the margin beside that pane's composer. Buttons stack UPWARD
# from the control row, so the first one always sits nearest the row the eye is already on.
# Created lazily: a pane with nothing assigned to a side costs nothing.
$script:sideStrips = @()
# (sideMinBtn lived here: a floor of 18px that side buttons could shrink to. Side strips now use
# the control row's size or hide, so there is nothing left to shrink and no floor to set.)

function New-SideStrip([string]$side) {
    $sf = New-Object LayeredForm
    $sf.Text = 'Claude Buttons'
    $sf.TopMost = $true
    $sf.FormBorderStyle = 'None'
    $sf.ShowInTaskbar = $false
    $sf.AutoSize = $true
    $sf.AutoSizeMode = 'GrowAndShrink'
    $sf.StartPosition = 'Manual'
    $sf.Location = New-Object System.Drawing.Point(-4000, -4000)
    $sf.BackColor = $script:barColor
    $sp = New-Object System.Windows.Forms.FlowLayoutPanel
    $sp.FlowDirection = 'BottomUp'      # first button at the bottom, nearest the control row
    $sp.WrapContents = $false
    $sp.AutoSize = $true
    $sp.AutoSizeMode = 'GrowAndShrink'
    $sp.Padding = New-Object System.Windows.Forms.Padding((S(2)), (S(3)), (S(2)), (S(3)))
    [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($sp, $true, $null)
    $sf.Controls.Add($sp)
    @{ Form = $sf; Panel = $sp; Side = $side }
}

# Fill one side strip. Side buttons are ALWAYS square icons: the bar is only as wide as the
# margin allows, and a text pill would either overflow into the composer or force the bar wide
# enough to cover chat content. A button with no icon falls back to a two-character initialism.
function Build-SideStrip($strip, [string]$paneTitle, [bool]$isPrimary, [int]$btnSize) {
    $panel = $strip.Panel
    $panel.SuspendLayout()
    $old = @($panel.Controls)
    $panel.Controls.Clear()
    # Filter by bar BEFORE building, exactly like Build-StripPanel does for the row. Filtering
    # per-item instead (and leaving $vis unfiltered) meant the group's `members` list below was
    # still drawn from every bar: a group split across two bars showed a different membership in
    # the row's flyout than in the side strip's, and its off-bar members rendered in both.
    $vis = @(Get-VisibleButtons $paneTitle $isPrimary | Where-Object { (Get-ButtonBar $_) -eq $strip.Side })
    $seenGroup = @{}
    foreach ($src in $vis) {
        $gname = [string]$src.group
        if ($gname) {
            if ($seenGroup.ContainsKey($gname)) { continue }
            $seenGroup[$gname] = $true
            $def = Get-GroupDef $gname
            $b = [pscustomobject]@{
                __isGroup = $true; group = $gname
                members = @($vis | Where-Object { [string]$_.group -eq $gname })
                text = ''; label = $def.label; short = $def.short; icon = $def.icon; bar = $strip.Side
            }
        } else { $b = $src }
        $btn = New-Object PillButton
        $btn.Tag = $b
        $btn.Width = $btnSize; $btn.Height = $btnSize
        $glyph = if ($b.icon) { Get-IconGlyph ([string]$b.icon) } else { $null }
        if ($glyph) {
            $btn.Font = if ($script:iconFontSide) { $script:iconFontSide } else { $script:iconFontPanel }
            $btn.Text = $glyph; $btn.Glyph = $true; $btn.Bold = $true
        } else {
            $btn.Font = if ($script:sideTextFont) { $script:sideTextFont } else { $script:btnFont }
            $lbl = [string]$(if ($b.short) { $b.short } else { $b.label })
            $btn.Text = if ($lbl.Length -gt 2) { $lbl.Substring(0, 2) } else { $lbl }
        }
        $btn.Margin = New-Object System.Windows.Forms.Padding(0, (S(2)), 0, (S(2)))
        $btn.BackColor = $script:barColor
        $btn.Fill = $script:barColor
        $btn.HoverFill = $colHover
        $btn.DownFill = $colDown
        if ($b.toggle) { $btn.Toggled = (Get-ToggleState $b) }
        $btn.ForeColor = Get-ButtonFore $b $false
        if ($b.chat) { $btn.Accent = $colAccent }
        $btn.AccessibleName = [string]$b.label
        $btn.ContextMenuStrip = $btnMenu
        $btn.add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $script:menuSource = $this } })
        $btn.add_Click({ Invoke-PillClick $this })
        $btn.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
        $btn.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
        $btn.add_Repaint({ Render-StripFor $this })
        if ($b.__isGroup) { $btn.add_MouseEnter({ Show-GroupFlyout $this $false }) }
        $panel.Controls.Add($btn)
    }
    # Added LAST so BottomUp puts it at the OUTER end of the stack. Added first, it sat at
    # the bottom under every button, reading as an afterthought tacked beneath the bar.
    if ($script:kebabBar -eq $strip.Side) {
        $sg = New-Object GripHandle
        $sg.BackColor = $script:barColor
        $sg.DotColor = $colIcon
        $sg.HoverFill = $colHover
        $sg.DownFill = $colDown
        $sg.Width = $btnSize; $sg.Height = $btnSize
        $sg.Margin = New-Object System.Windows.Forms.Padding(0, (S(2)), 0, (S(2)))
        $sg.ContextMenuStrip = $gripMenu
        $sg.add_MouseUp({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $gripMenu.Show($this, $_.Location) } })
        $sg.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
        $sg.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
        $sg.add_Repaint({ Render-StripFor $this })
        $panel.Controls.Add($sg)
    }
    $panel.ResumeLayout()
    foreach ($o in $old) { $o.Dispose() }
    return $panel.Controls.Count
}

function New-MirrorStrip {
    $mf = New-Object LayeredForm
    $mf.Text = 'Claude Buttons'
    $mf.TopMost = $true   # see the main form
    $mf.FormBorderStyle = 'None'
    $mf.ShowInTaskbar = $false
    $mf.AutoSize = $true
    $mf.AutoSizeMode = 'GrowAndShrink'
    $mf.StartPosition = 'Manual'
    $mf.Location = New-Object System.Drawing.Point(-4000, -4000)
    $mf.BackColor = $script:barColor
    $mp = New-Object System.Windows.Forms.FlowLayoutPanel
    $mp.FlowDirection = 'LeftToRight'
    $mp.WrapContents = $false
    $mp.AutoSize = $true
    $mp.AutoSizeMode = 'GrowAndShrink'
    $mp.Padding = New-Object System.Windows.Forms.Padding((S(3)), (S(2)), (S(3)), (S(2)))
    [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($mp, $true, $null)
    $mf.Controls.Add($mp)
    $mg = New-Object GripHandle
    $mg.BackColor = $script:barColor
    $mg.DotColor = $colIcon
    $mg.HoverFill = $colHover
    $mg.DownFill = $colDown
    $mg.Width = $pillH
    $mg.Height = $pillH
    $mg.Margin = New-Object System.Windows.Forms.Padding((S(3)))
    $mg.ContextMenuStrip = $gripMenu
    $mg.add_MouseUp({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $gripMenu.Show($this, $_.Location) } })
    $mg.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
    $mg.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
    $mg.add_Repaint({ Render-StripFor $this })
    @{ Form = $mf; Panel = $mp; Grip = $mg }
}

# Fill one strip panel with the buttons visible for a given pane
# A group's own face in the row. Falls back to the group name + a generic icon when the config
# has no "groups" entry for it, so grouping works the moment a button gets a group field.
function Get-GroupDef([string]$name) {
    $icon = 'more'; $label = $name; $short = $null
    try {
        $g = $script:config.groups.$name
        if ($g) {
            if ($g.icon) { $icon = [string]$g.icon }
            if ($g.label) { $label = [string]$g.label }
            if ($g.short) { $short = [string]$g.short }
        }
    } catch {}
    return @{ icon = $icon; label = $label; short = $short }
}

# Which buttons apply to a pane, by scope alone (bar assignment is the caller's business).
function Get-VisibleButtons([string]$paneTitle, [bool]$isPrimary) {
    $vis = @()
    foreach ($b in $script:config.buttons) {
        $visible = if (-not $b.chat -and -not $b.chatTitle) { $true }                 # global: every pane
                   elseif ($b.chatTitle) { $paneTitle -and ($b.chatTitle -eq $paneTitle) }
                   elseif ($isPrimary) { Test-ChatButtonVisible $b }                  # session-id fallback: primary only
                   else { $false }
        if ($visible) { $vis += $b }
    }
    return $vis
}

function Build-StripPanel($destPanel, $destGrip, [string]$paneTitle, [bool]$isPrimary) {
    $destPanel.SuspendLayout()
    $old = @($destPanel.Controls | Where-Object { $_ -ne $destGrip })
    $destPanel.Controls.Clear()
    if ($script:kebabBar -eq 'row') { $destPanel.Controls.Add($destGrip) }
    # Resolve visibility first, so buttons sharing a "group" can collapse behind ONE group
    # button that opens a flyout. The group takes the row position of its first member.
    # Only the buttons that live on THIS bar; the rest are drawn by the side strips.
    $vis = @(Get-VisibleButtons $paneTitle $isPrimary | Where-Object { (Get-ButtonBar $_) -eq 'row' })
    $seenGroup = @{}
    foreach ($src in $vis) {
        $gname = [string]$src.group
        if ($gname) {
            if ($seenGroup.ContainsKey($gname)) { continue }   # already represented by its group button
            $seenGroup[$gname] = $true
            $def = Get-GroupDef $gname
            $b = [pscustomobject]@{
                __isGroup = $true; group = $gname
                members = @($vis | Where-Object { [string]$_.group -eq $gname })
                text = ''; label = $def.label; short = $def.short; icon = $def.icon
            }
        } else { $b = $src }
        $btn = New-Object PillButton
        $btn.Tag = $b
        $btn.Height = $pillH
        Set-PillFace $btn
        if ($b.toggle) { $btn.Toggled = (Get-ToggleState $b) }
        $btn.Margin = New-Object System.Windows.Forms.Padding((S(3)))
        $btn.BackColor = $script:barColor
        # Icon glyphs use a soft grey (like Claude's own toolbar icons, not stark white);
        # text buttons stay the warmer off-white so long labels are less harsh.
        $btn.ForeColor = Get-ButtonFore $b $false
        # Icon buttons carry no pill background (they blend into the bar like Claude's own
        # toolbar icons, with only a hover highlight); text buttons keep the subtle fill.
        $btn.Fill = if ($b.icon) { $script:barColor } else { $colFill }
        $btn.Bold = [bool]$b.icon   # thicker strokes on icon glyphs
        $btn.Glyph = [bool]$b.icon
        $btn.HoverFill = $colHover
        $btn.DownFill = $colDown
        if ($b.chat) { $btn.Accent = $colAccent }
        # Accessible name for screen readers: the label (not the icon glyph), + scope + toggle state.
        $an = [string]$b.label
        if ($b.toggle) { $an += if ($btn.Toggled) { ', on' } else { ', off' } }
        if ($b.chat -or $b.chatTitle) { $an += ', this chat' } else { $an += ', global' }
        $btn.AccessibleName = $an
        $btn.ContextMenuStrip = $btnMenu
        $btn.add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Right) { $script:menuSource = $this } })
        $btn.add_Click({ Invoke-PillClick $this })
        $btn.add_MouseEnter({ $script:hoverCtrl = $this; $script:hoverAt = Get-Date })
        $btn.add_MouseLeave({ if ($script:hoverCtrl -eq $this) { $script:hoverCtrl = $null } })
        $btn.add_Repaint({ Render-StripFor $this })   # recomposite the layered strip on hover/toggle/press
        if ($b.__isGroup) { $btn.add_MouseEnter({ Show-GroupFlyout $this $false }) }
        $destPanel.Controls.Add($btn)
    }
    $destPanel.ResumeLayout()
    foreach ($o in $old) { $o.Dispose() }
}

function Rebuild-Buttons {
    # The flyout's member buttons carry .Tag references into the config objects we are about to
    # replace, so it cannot outlive a rebuild. The menu paths all hide it themselves, but the
    # TICK does not: an external write to buttons.json (/pin, an agent) or a compact-mode flip
    # rebuilds with no dismissal, and a CLICK-PINNED flyout is skipped by the tick's own
    # dismissal check ($flyPinned) - so it stayed on screen listing buttons that no longer
    # exist, owned by a disposed control. Hide it here and every caller is covered at once.
    Hide-GroupFlyout
    $script:armedBtn = $null
    $script:menuSource = $null
    $script:hoverCtrl = $null
    if ($tipForm.Visible) { $tipForm.Hide() }
    $form.SuspendLayout()
    Build-StripPanel $panel $grip $script:uiaTitle $true
    $form.ResumeLayout()
    Update-LayeredStrip $form $panel
    for ($i = 0; $i -lt $script:mirrors.Count; $i++) {
        $mTitle = if (($i + 1) -lt $script:panes.Count) { $script:panes[$i + 1].Title } else { $null }
        $script:mirrors[$i].Form.SuspendLayout()
        Build-StripPanel $script:mirrors[$i].Panel $script:mirrors[$i].Grip $mTitle $false
        $script:mirrors[$i].Form.ResumeLayout()
        Update-LayeredStrip $script:mirrors[$i].Form $script:mirrors[$i].Panel
    }
    # Side strips use the SAME button size as the control row, never a smaller one.
    #
    # This used to size each strip to the margin it had to live in - `min($pillH, $room - 6)` -
    # so a narrower pane drew smaller buttons. That is defensible in isolation, but it made the
    # panel the only thing on screen that changes size when the window moves to another monitor:
    # the app's own buttons keep their size, and the strip did not. $pillH is 27 logical px
    # precisely because that matches the app's icon rhythm, so scaling away from it is scaling
    # away from the thing the panel is supposed to look like it belongs to.
    #
    # The trade this makes deliberately: where the margin is too narrow for a full-size button,
    # the strip now HIDES rather than shrinking. A missing bar is easier to understand than a bar
    # whose buttons are a different size than they were a moment ago on the other screen.
    for ($i = 0; $i -lt $script:sideStrips.Count; $i++) {
        $st = $script:sideStrips[$i]
        $pIdx = [int][Math]::Floor($i / 2)   # [int] ROUNDS in PowerShell: [int](3/2) is 2
        if ($pIdx -ge $script:panes.Count) { if ($st.Form.Visible) { $st.Form.Hide() }; continue }
        $pn = $script:panes[$pIdx]
        $room = if ($st.Side -eq 'left') { [int]$pn.LeftRoom } else { [int]$pn.RightRoom }
        # NOT scaled by DPI, deliberately. S() would multiply by the monitor's scale, which keeps
        # a control the same PHYSICAL size across monitors - correct for the control row, which
        # has to line up with the app's own bottom bar. A side strip lines up with nothing: it
        # floats in the pane margin, and the panel's owner wants it to look identical on every
        # screen rather than to track each monitor's scale. Scaling it made it 14px on one
        # monitor and 21px on the other, which reads as the bar shrinking when the window moves.
        # ...unless the user chose to follow the monitor's scaling (sideFollowScale).
        $size = Get-SideBtnPx
        $st.BtnSize = $size
        if (($room - (S 6)) -lt $size) { $st.Form.Hide(); continue }
        # The stack is bottom-anchored but the FORM grows from its Top, so adding a button made
        # the whole bar drop until the next tick recomputed the position and snapped it back up.
        # Pin the bottom edge here and the growth goes upward straight away; the tick's exact
        # placement then lands on the same pixel instead of correcting a visible jump.
        $wasVisible = $st.Form.Visible
        $keepBottom = $st.Form.Bottom
        $st.Form.SuspendLayout()
        $n = Build-SideStrip $st $pn.Title ($pIdx -eq 0) $size
        $st.Form.ResumeLayout()
        if ($n -eq 0) { $st.Form.Hide(); continue }
        if ($wasVisible) { $st.Form.Top = $keepBottom - $st.Form.Height }
        Update-LayeredStrip $st.Form $st.Panel
    }
}
[void](Read-ActiveSession)
Rebuild-Buttons

# ---------- Window tracking ----------
$script:target = [IntPtr]::Zero
$script:targetPid = [uint32]0
$script:myPid = [uint32](Get-Process -Id $PID).Id
$script:autoMove = $false

# Is a pane's spot on Claude actually visible (vs covered by another app)? The strips are
# TopMost so they never flash on focus change; this is what stops them bleeding through a
# window that covers Claude - we hide a strip whose pane is occluded. Fails OPEN (show) so a
# probe glitch never hides a valid strip. Our own strip windows at the point count as visible
# (Claude is behind them).
function Test-PaneVisible([int]$x, [int]$y) {
    $root = [CkWin]::RootAtPoint($x, $y)
    if ($root -eq [IntPtr]::Zero -or $root -eq $script:target) { return $true }
    $p = [uint32]0
    [void][CkWin]::GetWindowThreadProcessId($root, [ref]$p)
    if ($p -eq $script:targetPid -or $p -eq $script:myPid) { return $true }
    if ([CkWin]::IsTopmost($root)) { return $true }   # transient top-most overlay (e.g. screen snip)
    return $false
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 50
$timer.add_Tick({
    # The run marker's sign of life, once a minute, first - before any early return, so a panel
    # that is hidden (Claude in the background) or mid-send still counts as alive.
    if (((Get-Date) - $script:runMarkerAt).TotalSeconds -ge 60) { Write-RunMarker }
    if ($script:sending) { return }   # don't touch the UI mid-send
    try {
        # Close open menus when the mouse leaves them (the window never takes focus,
        # so Windows' own click-outside dismissal is unreliable here)
        $menusOpen = @(@($gripMenu, $btnMenu) | Where-Object { $_.Visible })
        if ($menusOpen.Count -gt 0) {
            $p = [System.Windows.Forms.Cursor]::Position
            $inside = $form.Bounds.Contains($p)
            if (-not $inside) {
                foreach ($ms in $script:mirrors) { if ($ms.Form.Bounds.Contains($p)) { $inside = $true; break } }
            }
            if (-not $inside) {
                foreach ($m in $menusOpen) { if (Test-CursorInDropDown $m) { $inside = $true; break } }
            }
            $click = (([CkWin]::GetAsyncKeyState(0x01) -band 0x8001) -ne 0) -or (([CkWin]::GetAsyncKeyState(0x02) -band 0x8001) -ne 0)
            if ($inside) {
                $script:menuAway = 0
            } else {
                $script:menuAway++
                if ($click -or $script:menuAway -ge 10) {   # click outside OR ~2 s away
                    foreach ($m in $menusOpen) { $m.Close() }
                    $script:menuAway = 0
                }
            }
        } else {
            $script:menuAway = 0
        }

        # Reset the "Confirm?" state after 3 s
        if ($script:armedBtn -and ((Get-Date) - $script:armedAt).TotalSeconds -gt 3) {
            try { Set-PillFace $script:armedBtn } catch {}
            $script:armedBtn = $null
        }

        # Find/validate the Claude window FIRST (HWND can be reused - check PID still matches).
        # Doing the visibility gate up here means the expensive UIA pass below is skipped
        # entirely while the panel is hidden (Claude backgrounded) - big battery/CPU win.
        if ($script:target -ne [IntPtr]::Zero) {
            $p = [uint32]0
            [void][CkWin]::GetWindowThreadProcessId($script:target, [ref]$p)
            if (-not [CkWin]::IsWindow($script:target) -or $p -ne $script:targetPid) { $script:target = [IntPtr]::Zero }
        }
        if ($script:target -eq [IntPtr]::Zero) {
            $script:target = [CkWin]::FindTarget($targetTitle, $targetProcess)
            if ($script:target -ne [IntPtr]::Zero) {
                $p = [uint32]0
                [void][CkWin]::GetWindowThreadProcessId($script:target, [ref]$p)
                $script:targetPid = $p
                [WinHook]::TargetPid = $p   # scope object-event noise to Claude's process
                [WinHook]::Touch()          # a freshly (re)found window needs a full pass
            }
        }
        # THE CLIPBOARD LEASE SWEEP. Deliberately ABOVE the $show gate: a lease can only be
        # released by evidence, and two of the three kinds of evidence - the app exiting, and
        # something else taking the clipboard - arrive exactly when the panel is hidden because
        # Claude was minimised or closed. Gating this on visibility would strand the user's
        # clipboard for as long as they kept Claude out of the way.
        # $script:, not $leaseSweptAt: a bare assignment inside this timer scriptblock creates a
        # LOCAL that vanishes on the next tick, so the throttle would never throttle.
        if ($script:clipLease -and ((Get-Date) - $script:leaseSweptAt).TotalMilliseconds -ge 250) {
            $script:leaseSweptAt = Get-Date
            try { Update-ClipboardLease } catch {}
        }
        # Show whenever Claude is on-screen (not minimized), even if it is not the active window -
        # so the strips stay available and you can click a button from another window; the click
        # then pulls Claude forward and focuses that pane's composer before typing.
        $show = ($script:target -ne [IntPtr]::Zero) -and
                (-not [CkWin]::IsIconic($script:target)) -and
                [CkWin]::IsWindowVisible($script:target)
        if (-not $show) {
            if ($form.Visible) { $form.Hide() }
            foreach ($ms in $script:mirrors) { if ($ms.Form.Visible) { $ms.Form.Hide() } }
            foreach ($ss in $script:sideStrips) { if ($ss.Form.Visible) { $ss.Form.Hide() } }
            if ($tipForm.Visible) { $tipForm.Hide() }
            if ($gripMenu.Visible) { $gripMenu.Close() }
            if ($btnMenu.Visible) { $btnMenu.Close() }
            Hide-GroupFlyout
            return
        }

        # --- from here the panel IS showing; the per-tick work below only runs then ---

        # Keep per-window scale current (the window may move between monitors)
        $ws = [CkWin]::WindowScale($script:target)
        if ($ws -gt 0) { $script:winScale = $ws }

        # ...and RESIZE the buttons to match, not just reposition them.
        #
        # S() sized every control from the scale captured at startup, while SW() positioned them
        # from the window's current monitor. On a single-DPI desktop that is invisible. Across
        # monitors of different DPI it is not: the Claude app is per-monitor DPI aware and redraws
        # its own icons at the new scale, so a panel frozen at the old one is the only thing on
        # screen that changes size relative to everything around it. Measured here: 3840x2160 at
        # 144 DPI beside 2560x1080 at 96, so a panel started on the first drew 40px buttons next
        # to the app's 27px ones on the second.
        #
        # Rebuilding is the whole fix: control sizes are computed through S() when the buttons are
        # built, so re-running that with the new scale is what makes them match again. Guarded by
        # a comparison so an unchanged scale costs nothing - Rebuild-Buttons disposes and recreates
        # every control, which would flicker on every tick.
        if ($ws -gt 0 -and [Math]::Abs($ws - $script:scale) -gt 0.01) {
            Write-CkLog ("Monitor scale changed {0} -> {1}; rebuilding buttons to match the app" -f $script:scale, $ws)
            $script:scale = $ws
            # $script: prefix is required. Inside the tick scriptblock a bare `$pillH = ...`
            # creates a LOCAL that vanishes when the tick returns, so every control would be
            # rebuilt from the OLD size and the fix would silently do nothing.
            # From the SETTING, not a hardcoded 27. This was written before the size became
            # configurable and kept resizing the row to the old constant on every monitor
            # change - so choosing 32 in the menu held until the window crossed to another
            # screen, at which point the row silently reverted.
            $script:pillH = S $script:btnLogical
            # The row's glyphs follow its button, so they are rebuilt on every scale change - and
            # side bars that follow the monitor's scaling change size here too, glyphs with them.
            Update-PanelIconFont
            Rebuild-Buttons
        }

        # stateGlob poll (~1 s): keep glob-backed toggle buttons truthful even when
        # an agent, hook or another machine changes the state behind our back
        if (((Get-Date) - $script:stateGlobLast).TotalMilliseconds -ge 1000) {
            $script:stateGlobLast = Get-Date
            $allPanels = @($panel) + @($script:mirrors | ForEach-Object { $_.Panel }) + @($script:sideStrips | ForEach-Object { $_.Panel })
            foreach ($pnl in $allPanels) {
                foreach ($c in $pnl.Controls) {
                    if ($c -is [PillButton] -and $c.Tag -and $c.Tag.toggle -and $c.Tag.stateGlob) {
                        $truth = Get-ToggleState $c.Tag
                        if ($c.Toggled -ne $truth) { $c.Toggled = $truth }
                    }
                }
            }
        }

        # Reload buttons.json on change (e.g. /pin), or keep retrying during the self-heal window
        # after a startup fallback (real file may be unchanged after a transient lock).
        $wt = (Get-Item $configPath -ErrorAction SilentlyContinue).LastWriteTimeUtc
        $dirty = $false
        $healing = $script:cfgHealUntil -and ((Get-Date) -lt $script:cfgHealUntil)
        if ($wt -and ($wt -ne $script:cfgTime -or $healing)) {
            $new = Read-FreshConfig
            if ($new) {
                $script:config = $new; $script:cfgTime = $wt; $script:cfgHealUntil = $null; $dirty = $true
                # A changed composer name/type takes effect now, not at the next restart.
                if (Set-ComposerConfig $script:config) {
                    $script:composerTypeWarned = $null
                    $script:uiaLast = Get-Date '2000-01-01'; $script:uiaStable = 0
                }
            }
        }
        if ($script:cfgHealUntil -and (Get-Date) -ge $script:cfgHealUntil) { $script:cfgHealUntil = $null }  # give up healing
        if (Read-ActiveSession) { $dirty = $true }
        # Hide chat buttons when the "active chat" signal is older than 10 min
        $exp = $false
        if ($script:activeSession -and $script:activeTs) {
            $exp = ([DateTime]::UtcNow - $script:activeTs).TotalMinutes -gt 10
        }
        if ($exp -ne $script:activeExpired) { $script:activeExpired = $exp; $dirty = $true }
        # Read the displayed chat + chat area from the app's UI (cached, backs off when stable).
        # A Claude window event (move/resize/show/hide/name/foreground) lets this walk run
        # NOW instead of waiting out its 1.5s->5s stability backoff, so the strip re-aligns
        # promptly after Claude moves or the displayed chat switches. When no event arrived,
        # the existing backoff stands untouched - events only ever make it re-read SOONER,
        # never more often while nothing is happening, so idle cost is unchanged.
        if ([WinHook]::Consume()) { $script:uiaLast = [DateTime]'2000-01-01'; $script:uiaStable = 0 }
        Update-UiaInfo
        if ($script:uiaDirty) { $script:uiaDirty = $false; $dirty = $true }

        # A Claude modal/menu is covering the composers: hide every strip, but keep the mirrors
        # alive and KEEP POLLING. This deliberately sits AFTER Update-UiaInfo - gating it in the
        # $show check above would return before the UIA read, so the strips could never notice
        # the dialog closing and would stay hidden forever.
        if ($script:composerLost) {
            if ($form.Visible) { $form.Hide() }
            foreach ($ms in $script:mirrors) { if ($ms.Form.Visible) { $ms.Form.Hide() } }
            foreach ($ss in $script:sideStrips) { if ($ss.Form.Visible) { $ss.Form.Hide() } }
            if ($tipForm.Visible) { $tipForm.Hide() }
            if ($gripMenu.Visible) { $gripMenu.Close() }
            if ($btnMenu.Visible) { $btnMenu.Close() }
            $script:uiaInterval = 400   # re-check often so they come back promptly
            return
        }

        # One mirror strip per ADDITIONAL pane (side-by-side / grid view)
        $wantMirrors = [Math]::Max(0, $script:panes.Count - 1)
        while ($script:mirrors.Count -lt $wantMirrors) {
            $script:mirrors = @($script:mirrors) + (New-MirrorStrip)
            $dirty = $true
        }
        while ($script:mirrors.Count -gt $wantMirrors) {
            $m = $script:mirrors[$script:mirrors.Count - 1]
            $script:mirrors = @($script:mirrors | Select-Object -First ($script:mirrors.Count - 1))
            Clear-FlyoutForForm $m.Form   # a pinned flyout must not outlive the strip that owns it
            try { $m.Form.Close(); $m.Form.Dispose() } catch {}
            $dirty = $true
        }
        # Two side strips per pane, in the same order as $script:panes.
        $wantSides = $script:panes.Count * 2
        while ($script:sideStrips.Count -lt $wantSides) {
            $side = if ($script:sideStrips.Count % 2 -eq 0) { 'left' } else { 'right' }
            $script:sideStrips = @($script:sideStrips) + (New-SideStrip $side)
            $dirty = $true
        }
        while ($script:sideStrips.Count -gt $wantSides) {
            $sx = $script:sideStrips[$script:sideStrips.Count - 1]
            $script:sideStrips = @($script:sideStrips | Select-Object -First ($script:sideStrips.Count - 1))
            Clear-FlyoutForForm $sx.Form   # same for a flyout opened from a side bar
            try { $sx.Form.Close(); $sx.Form.Dispose() } catch {}
            $dirty = $true
        }
        if ($dirty) { Rebuild-Buttons }

        # LIVE geometry, every tick. Discovering which panes exist needs a full tree walk, which
        # is expensive and therefore throttled - but where they ARE must never lag, or the strip
        # trails behind a composer that just grew from typing/pasting. Re-reading one cached
        # element's rectangle per pane is cheap, and the dock point is stored relative to the
        # composer, so this tracks it exactly without redoing the walk.
        foreach ($pn in $script:panes) {
            if (-not $pn.Composer -or $null -eq $pn.DockDX) { continue }
            try {
                $cb = $pn.Composer.CurrentRect()
                if ($cb.Width -gt 0 -and $cb.Height -gt 0) {
                    $pn.Cx = [int]$cb.X; $pn.Cy = [int]$cb.Y
                    $pn.Cw = [int]$cb.Width; $pn.Ch = [int]$cb.Height
                    $pn.DockX = [int]$cb.X + $pn.DockDX
                    $pn.DockY = [int]($cb.Y + $cb.Height) + $pn.DockDY
                }
            } catch {}
        }
        if ($script:panes.Count -gt 0 -and $script:panes[0].Cx) {
            $p0 = $script:panes[0]
            $script:paneCRect = @{ X = $p0.Cx; Y = $p0.Cy; W = $p0.Cw; H = $p0.Ch; DockX = $p0.DockX; DockY = $p0.DockY; Anchored = $p0.Anchored }
        }

        $r = New-Object CkWin+RECT
        if (-not [CkWin]::GetWindowRect($script:target, [ref]$r)) { return }
        $winW = $r.Right - $r.Left

        # Center over the chat area (Primary pane), not the whole window, when known
        $areaL = $r.Left; $areaW = $winW
        if ($script:paneRect) {
            $areaL = $r.Left + $script:paneRect.OffL
            $areaW = $script:paneRect.Width
        }

        # Compact mode with hysteresis (measured against the NARROWEST pane in grid view)
        $minPaneW = $areaW
        foreach ($pn in $script:panes) { if ($pn.Width -lt $minPaneW) { $minPaneW = $pn.Width } }
        $avail = $minPaneW - (S $script:reservedW)
        $newCompact = $script:compact
        if (-not $script:compact -and (Get-StripWidth $false) -gt $avail) { $newCompact = $true }
        elseif ($script:compact -and (Get-StripWidth $false) -lt ($avail - (S(60)))) { $newCompact = $false }
        if ($newCompact -ne $script:compact) { $script:compact = $newCompact; Rebuild-Buttons }

        # Static dock: always on the primary pane's composer control row, after the mic.
        if ($null -ne $script:paneCRect) {
            $c = $script:paneCRect
            $startX = $c.DockX + (SW $script:stripGap)
            $room = [Math]::Max(1, ($c.X + $c.W) - $startX - $form.Width)
            $x = $startX + [int]($script:relX * $room)
            $y = $c.DockY - [int]($form.Height / 2) + (SW $script:vNudge)
        } else {
            # Legacy: dock on the app's own bottom button row.
            $paneBottom = $r.Bottom - $script:paneBottomOff
            $startX = if ($null -ne $script:leftEdgeOff) { $r.Left + $script:leftEdgeOff + (SW $script:stripGap) } else { $areaL }
            $room = [Math]::Max(1, ($areaL + $areaW) - $startX - $form.Width)
            $x = $startX + [int]($script:relX * $room)
            if ($null -ne $script:rowCenterOff) {
                $y = $paneBottom - $script:rowCenterOff - [int]($form.Height / 2)
            } else {
                $y = $paneBottom - (SW $script:fallbackRow) - [int]($form.Height / 2)
            }
            $y += (SW $script:vNudge)   # user vertical nudge
        }
        $x = [Math]::Max($r.Left + 4, [Math]::Min($x, $r.Right - $form.Width - 4))
        $y = [Math]::Max($r.Top + 4, [Math]::Min($y, $r.Bottom - $form.Height - 2))
        # Hide this strip if its pane on Claude is covered by another app (no bleed-through).
        # Probe on the control row just LEFT of the strip (over Claude's mic) - that's adjacent
        # to the strip, so coverage of the strip is detected immediately, not only once the
        # composer's center gets covered.
        $mainVis = $true
        if ($script:paneCRect) {
            # Anchor gone = a Claude modal/menu is over the composer: hide rather than drift left.
            if (-not $script:paneCRect.Anchored) { $mainVis = $false }
            else { $mainVis = Test-PaneVisible ([int]($script:paneCRect.DockX - 5)) ([int]$script:paneCRect.DockY) }
        }
        if (-not $mainVis) {
            if ($form.Visible) { $form.Hide() }
        } else {
            $desired = New-Object System.Drawing.Point($x, $y)
            if ($form.Location -ne $desired) {
                $script:autoMove = $true
                $form.Location = $desired
                $script:autoMove = $false
            }
            if ($panel.Controls.Count -eq 0) { if ($form.Visible) { $form.Hide() } }
            elseif (-not $form.Visible) { $form.Show(); Update-LayeredStrip $form $panel }
        }

        # Side strips: in the margin beside each pane's composer, bottom aligned to the control
        # row so the stack grows upward from where the eye already is. Hidden by the same rules
        # as that pane's row strip: no anchor (a Claude modal is over the composer) or another
        # app covering the pane means the side bars go too, or they float over the dialog.
        for ($si = 0; $si -lt $script:sideStrips.Count; $si++) {
            $st = $script:sideStrips[$si]
            $sForm = $st.Form
            # [int] ROUNDS in PowerShell ([int](3/2) -> 2), which paired strip 3 with the wrong
            # pane: one pane lost its right bar and its neighbour drew two on top of each other.
            $pIdx = [int][Math]::Floor($si / 2)
            if ($pIdx -ge $script:panes.Count -or $sForm.Controls[0].Controls.Count -eq 0) {
                if ($sForm.Visible) { $sForm.Hide() }
                continue
            }
            $pn = $script:panes[$pIdx]
            if (-not $pn.Cx) { if ($sForm.Visible) { $sForm.Hide() }; continue }
            $room = if ($st.Side -eq 'left') { [int]$pn.LeftRoom } else { [int]$pn.RightRoom }
            # Same threshold as the sizing pass above: full-size button or no bar at all. These
            # two must agree - if placement kept a bar the sizing pass had hidden (or the other
            # way round), the strip would flicker on every tick.
            # Unscaled, to agree with the sizing pass - if these two disagreed the strip would
            # flicker on every tick, appearing and vanishing as each pass reached its own verdict.
            if ($room -lt ((Get-SideBtnPx) + (S 6))) { if ($sForm.Visible) { $sForm.Hide() }; continue }
            # Anchor to the CHAT's own left/right edges, exactly as the row bar anchors to its
            # bottom edge. Hugging a derived "pane edge" instead gave every pane a different
            # answer: a pane edge is not measured, it is the midpoint between neighbouring
            # composers, so the leftmost pane threw its bar out to the window edge and the
            # middle panes dropped theirs in the gap between two chats.
            # Anchor to the CONTROL ROW's outermost controls - the same kind of measured anchor
            # the row bar itself docks against. Every inferred edge tried before this (window,
            # midpoint between composers, column cluster) gave a different answer per pane.
            # The composer element is only the TEXT AREA - the control row below it is wider, so
            # the composer's right edge sits left of the row's own outermost controls. The pane
            # rect is the real outer bound. Used only when it came from a measured UIA pane
            # group; otherwise fall back to clearing the row, which is never worse than today.
            # Anchor BOTH sides to the chat itself, which is measured, and never to the pane rect,
            # which is not. Two wrong answers were tried here: PaneR put the bar at the window's
            # far right edge, out past a second empty pane; rowR + gap put it immediately right of
            # the model picker, inside the chat. The right-hand equivalent of the left's rowL is
            # the composer's own right edge - the composer is a measured UIA element, and the bar
            # belongs in the margin just outside it.
            # Still clamped by the pane rect where that is real, so a bar can never be drawn off
            # the far side of the window if the composer measurement is wrong.
            # OUTWARD NUDGE, because the chat's visual edge cannot be measured. Every anchor here
            # is an element INSIDE the chat - the composer, the control row - but the chat is drawn
            # as a rounded container with padding beyond them, and that container is not in the
            # accessibility tree. So each anchor lands somewhere inside the box: the pane rect is
            # the window edge (far too wide), the row's outermost control is under the model
            # picker, the composer's right edge is under the chat's own padding. sideNudge moves
            # the bar outward from whichever anchor is closest, and the user dials it once.
            # Read once at startup, not per tick. A live read was added to make a look-and-adjust
            # loop possible, and it cost visible smoothness: this runs for every strip on every
            # tick, inside the same pass that repositions the bars, so a window drag turned into
            # a config property lookup per frame and the bars visibly lagged the window.
            # The setting is still a setting - it just takes effect on restart.
            # The left bar takes the same nudge whenever its anchor is ALSO inside the box (the
            # in-box "+") - see Get-SideBarX.
            $nudgeY = if ($st.Side -eq 'right') { [int](S $script:sideNudgeY) } else { 0 }
            $sx = Get-SideBarX $st.Side $pn ([int]$sForm.Width) ([int](S 6)) ([int](S 2)) ([int](S $script:sideNudge))
            # Line the lowest side BUTTON up with the row, not the form that contains it. The
            # panel's padding and the button's margin sit between the two, so aligning form
            # edges left the button a few px high. Measured off the control itself, so it stays
            # correct if either ever changes.
            $sBtm = $st.Panel.Controls[0]      # BottomUp: the first control is the bottom one
            $sCtr = $st.Panel.Top + $sBtm.Top + [int]($sBtm.Height / 2)
            $sy = [int]($pn.DockY + (SW $script:vNudge) + $nudgeY - $sCtr)
            $sx = [Math]::Max($r.Left + 2, [Math]::Min($sx, $r.Right - $sForm.Width - 2))
            $sy = [Math]::Max($r.Top + 2, [Math]::Min($sy, $r.Bottom - $sForm.Height - 2))
            $sVis = [bool]$pn.Anchored
            if ($sVis) { $sVis = Test-PaneVisible ([int]($sx + $sForm.Width / 2)) ([int]($sy + $sForm.Height - 4)) }
            if (-not $sVis) { if ($sForm.Visible) { $sForm.Hide() }; continue }
            $sDesired = New-Object System.Drawing.Point($sx, $sy)
            if ($sForm.Location -ne $sDesired) { $sForm.Location = $sDesired }
            if (-not $sForm.Visible) { $sForm.Show(); Update-LayeredStrip $sForm $st.Panel }
        }

        # Mirror strips: dock each under its own pane
        for ($i = 0; $i -lt $script:mirrors.Count; $i++) {
            $mForm = $script:mirrors[$i].Form
            if (($i + 1) -ge $script:panes.Count) { if ($mForm.Visible) { $mForm.Hide() }; continue }
            $pi = $script:panes[$i + 1]
            if ($pi.Cx) {
                # Composer mode: dock on this pane's control row, after its own buttons.
                $startX = $pi.DockX + (SW $script:stripGap)
                $room = [Math]::Max(1, ($pi.Cx + $pi.Cw) - $startX - $mForm.Width)
                $mx = $startX + [int]($script:relX * $room)
                $my = $pi.DockY - [int]($mForm.Height / 2) + (SW $script:vNudge)
            } else {
                $paneL = $r.Left + $pi.OffL
                $paneBottom = $r.Bottom - $pi.BottomOff
                $startX = if ($null -ne $pi.LeftOff) { $r.Left + $pi.LeftOff + (SW $script:stripGap) } else { $paneL }
                $room = [Math]::Max(1, ($paneL + $pi.Width) - $startX - $mForm.Width)
                $mx = $startX + [int]($script:relX * $room)
                $my = if ($null -ne $pi.RowCenter) { $paneBottom - $pi.RowCenter - [int]($mForm.Height / 2) + (SW $script:vNudge) }
                      else { $paneBottom - (SW $script:fallbackRow) - [int]($mForm.Height / 2) + (SW $script:vNudge) }
            }
            $mx = [Math]::Max($r.Left + 4, [Math]::Min($mx, $r.Right - $mForm.Width - 4))
            $my = [Math]::Max($r.Top + 4, [Math]::Min($my, $r.Bottom - $mForm.Height - 2))
            # Hide this mirror if its pane on Claude is covered by another app (probe just
            # left of the strip, on the control row - see the primary strip above).
            $mVis = $true
            if ($pi.Cx) {
                if (-not $pi.Anchored) { $mVis = $false }   # Claude modal over this pane's composer
                else { $mVis = Test-PaneVisible ([int]($pi.DockX - 5)) ([int]$pi.DockY) }
            }
            if (-not $mVis) {
                if ($mForm.Visible) { $mForm.Hide() }
            } else {
                $mDesired = New-Object System.Drawing.Point($mx, $my)
                if ($mForm.Location -ne $mDesired) { $mForm.Location = $mDesired }
                if ($script:mirrors[$i].Panel.Controls.Count -eq 0) { if ($mForm.Visible) { $mForm.Hide() } }
            elseif (-not $mForm.Visible) { $mForm.Show(); Update-LayeredStrip $mForm $script:mirrors[$i].Panel }
            }
        }

        # Keep every shown strip in the top-most band. One fell out while keeping WS_EX_TOPMOST
        # (see CkWin.BuriedUnderNormal) and stayed "visible" behind Claude, so no buttons showed
        # and nothing in the panel noticed. Checked twice a second, and only a strip that a normal
        # window really overlaps from above is moved - never a strip that is already on top.
        # Placed AFTER this tick's show/hide decisions for the row, side bars and mirrors, so a
        # strip about to be hidden (covered pane, Claude modal) is never raised over that window.
        if (((Get-Date) - $script:retopAt).TotalMilliseconds -ge 500) {
            $script:retopAt = Get-Date
            $stripForms = @($form) + @($script:mirrors | ForEach-Object { $_.Form }) + @($script:sideStrips | ForEach-Object { $_.Form })
            foreach ($sf in $stripForms) {
                if ($sf -and $sf.Visible -and $sf.IsHandleCreated -and [CkWin]::BuriedUnderNormal($sf.Handle)) {
                    [CkWin]::Retop($sf.Handle)
                    Write-CkLog 'A strip had fallen behind other windows; put it back on top'
                }
            }
        }

        # Group flyout dismissal. The group button and the flyout count as ONE region, or moving
        # diagonally toward the flyout would clip a neighbouring button and close it (the classic
        # menu-travel bug). A short grace period covers the gap between the two rects.
        # An open context menu holds the cursor off the flyout, so without this guard
        # right-clicking a member (or the group itself) closed the flyout out from under
        # the menu that was being opened on it.
        if ($script:flyForm -and $script:flyForm.Visible -and -not $script:flyPinned -and $menusOpen.Count -eq 0) {
            $cpF = [System.Windows.Forms.Cursor]::Position
            $inside = $script:flyForm.Bounds.Contains($cpF)
            if (-not $inside -and $script:flyOwner) {
                try { $inside = $script:flyOwner.RectangleToScreen($script:flyOwner.ClientRectangle).Contains($cpF) } catch {}
            }
            if ($inside) { $script:flyLeftAt = $null }
            else {
                if (-not $script:flyLeftAt) { $script:flyLeftAt = Get-Date }
                elseif (((Get-Date) - $script:flyLeftAt).TotalMilliseconds -gt 350) { Hide-GroupFlyout; $script:flyLeftAt = $null }
            }
        }

        # Fast hover-clear: WM_MOUSELEAVE can lag on a layered window, so proactively drop
        # the highlight on any button/kebab the cursor is no longer over (renders only on change).
        $cp = [System.Windows.Forms.Cursor]::Position
        $sweep = @($panel) + @($script:mirrors | ForEach-Object { $_.Panel }) + @($script:sideStrips | ForEach-Object { $_.Panel })
        if ($script:flyForm -and $script:flyForm.Visible) { $sweep += $script:flyForm }
        foreach ($pnl in $sweep) {
            foreach ($c in $pnl.Controls) {
                if ($c -is [PillButton] -or $c -is [GripHandle]) {
                    try { if (-not $c.RectangleToScreen($c.ClientRectangle).Contains($cp)) { $c.ClearHover() } } catch {}
                }
            }
        }

        # Hover tooltip + one-time first-run hint (our own tip box - the built-in ToolTip
        # does not show reliably on a window without focus)
        if (-not $script:balloonShown -and ($panel.Controls.Count -le 1)) {
            $script:balloonShown = $true
            $script:tipUntil = (Get-Date).AddSeconds(6)
            Show-TipForm (L 'firstRun') $grip
        }
        if ($script:tipUntil) {
            if ((Get-Date) -gt $script:tipUntil) { $script:tipUntil = $null; if ($tipForm.Visible) { $tipForm.Hide() } }
        } elseif (-not $script:tipsOff -and $menusOpen.Count -eq 0 -and $script:hoverCtrl) {
            # The first tip waits out the hover delay; but once a tip is already showing,
            # moving to a DIFFERENT control switches to it immediately. Without this the tip
            # stayed stuck on the first button and the next button's tip never appeared.
            $switching = $tipForm.Visible -and $script:tipCtrl -ne $script:hoverCtrl
            $firstShow = (-not $tipForm.Visible) -and (((Get-Date) - $script:hoverAt).TotalMilliseconds -gt 500)
            if ($switching -or $firstShow) {
                $txt = if ($script:hoverCtrl -eq $grip) { L 'gripTip' } else { Get-TipText $script:hoverCtrl.Tag }
                Show-TipForm $txt $script:hoverCtrl
                $script:tipCtrl = $script:hoverCtrl
            }
        } elseif ($tipForm.Visible) {
            $tipForm.Hide()
            $script:tipCtrl = $null
        }
    } catch {
        Write-CkLog "Tick error: $($_.Exception.Message)"
    }
})

$form.add_FormClosing({
    Save-PanelState
    # Why the panel is going, so a stop can be told from a crash. CloseReason covers Windows
    # shutting down (WindowsShutDown) and Task Manager's End task (TaskManagerClosing).
    $why = if ($script:exitReason) { $script:exitReason }
           elseif ([CkWin]::StopReason) { [CkWin]::StopReason }   # the UI-exception breaker
           else { "closed by Windows ($($_.CloseReason))" }
    Write-CkLog "Panel closing: $why"
    try { Remove-Item -LiteralPath $script:runMarker -Force -ErrorAction Stop } catch {}
})

if ($SmokeTest) {
    Write-Output "SMOKE-OK v$CB_VERSION`: $(@($panel.Controls | Where-Object { $_ -is [PillButton] }).Count) buttons, target='$targetTitle'/'$targetProcess', scale=$($script:scale), stripWidth=$(Get-StripWidth $false)px"
    exit 0
}

# Single instance (acquired before the message loop; a crash releases it via the OS)
$created = $false
$script:mutex = New-Object System.Threading.Mutex($true, 'Local\ClaudeButtonsPanel', [ref]$created)
if (-not $created) { Write-CkLog 'Another instance is already running - exiting' ; exit 0 }

# Only now: this process is THE panel for this session, so its path is the authoritative one.
Write-InstallMarker

# Only now, too: a second instance exits above and must not report on, or replace, the marker of
# the panel that is running.
$prevRun = Test-PreviousRun $script:runMarker
if ($prevRun) { Write-CkLog $prevRun }
$script:runStarted = Get-Date
Write-RunMarker
Write-CkLog "Panel started: v$CB_VERSION, pid $PID"
[CkWin]::InstallCrashLog($script:logPath)

[WinHook]::Start()   # let Windows push window move/resize/foreground/chat-switch events
$timer.Start()
try {
    [System.Windows.Forms.Application]::Run($form)
} catch {
    Write-CkLog "Panel crashed: $($_.Exception.GetType().Name): $($_.Exception.Message)"
    throw
} finally {
    $timer.Stop()
    [WinHook]::Stop()
    Write-CkLog 'Panel stopped'
    try { Remove-Item -LiteralPath $script:runMarker -Force -ErrorAction Stop } catch {}
}
