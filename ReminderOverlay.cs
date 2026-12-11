// MIT. Windows PowerShell 5.1 / .NET Framework-compatible, UI thread only.
// One fully click-through layered window; the existing Form owns all interaction.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace WaterAlarm {
    public sealed class ReminderOverlay : NativeWindow, IDisposable {
        private const int WS_POPUP = unchecked((int)0x80000000);
        private const int WS_EX_LAYERED = 0x00080000;
        private const int WS_EX_TRANSPARENT = 0x00000020;
        private const int WS_EX_NOACTIVATE = 0x08000000;
        private const int WS_EX_TOOLWINDOW = 0x00000080;
        private static readonly IntPtr Topmost = new IntPtr(-1);
        private const uint NoActivate = 0x0010, NoMove = 0x0002, NoSize = 0x0001, ShowWindow = 0x0040;
        private const uint ULW_ALPHA = 2;
        private bool disposed;

        [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X, Y; public POINT(int x, int y) { X=x; Y=y; } }
        [StructLayout(LayoutKind.Sequential)] private struct SIZE { public int Width, Height; public SIZE(int w, int h) { Width=w; Height=h; } }
        [StructLayout(LayoutKind.Sequential, Pack=1)] private struct BLEND { public byte Op, Flags, ConstantAlpha, AlphaFormat; }
        [StructLayout(LayoutKind.Sequential)] private struct BITMAPINFOHEADER {
            public uint Size; public int Width, Height; public ushort Planes, BitCount;
            public uint Compression, SizeImage; public int XPelsPerMeter, YPelsPerMeter;
            public uint ClrUsed, ClrImportant;
        }
        [DllImport("user32.dll", SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr dst, ref POINT pos, ref SIZE size, IntPtr src, ref POINT origin, uint key, ref BLEND blend, uint flags);
        [DllImport("user32.dll", SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("gdi32.dll", SetLastError=true)] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
        [DllImport("gdi32.dll", SetLastError=true)] private static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFOHEADER info, uint usage, out IntPtr bits, IntPtr section, uint offset);
        [DllImport("gdi32.dll", SetLastError=true)] private static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
        [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteObject(IntPtr obj);
        [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteDC(IntPtr dc);

        private static Win32Exception Failure(string api) { return new Win32Exception(Marshal.GetLastWin32Error(), api + " failed"); }
        private static bool InvalidObject(IntPtr value) { return value == IntPtr.Zero || value == new IntPtr(-1); }

        public ReminderOverlay(Rectangle screen, Rectangle closeArea, string message, string fontName, Color foreground, Color outline) {
            // Render before creating the HWND so a slow/failing render never blocks input.
            using (Bitmap bitmap = Render(screen.Size, closeArea, message, fontName, foreground, outline)) {
                try {
                    CreateParams cp = new CreateParams();
                    cp.Caption = "WaterAlarm visual reminder";
                    cp.Style = WS_POPUP;
                    cp.ExStyle = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
                    cp.X = screen.X; cp.Y = screen.Y; cp.Width = screen.Width; cp.Height = screen.Height;
                    CreateHandle(cp);
                    if (Handle == IntPtr.Zero) throw new InvalidOperationException("Layered HWND was not created.");
                    Upload(bitmap, screen.Location);
                    if (!SetWindowPos(Handle, Topmost, 0, 0, 0, 0, NoActivate | NoMove | NoSize | ShowWindow))
                        throw Failure("SetWindowPos(overlay)");
                } catch { Dispose(); throw; }
            }
        }

        // Used after showing the existing center Form: never activate either window.
        public static void RaiseCloseWindow(IntPtr hwnd) {
            if (!SetWindowPos(hwnd, Topmost, 0, 0, 0, 0, NoActivate | NoMove | NoSize))
                throw Failure("SetWindowPos(close area)");
        }

        protected override void WndProc(ref Message m) {
            // WS_EX_LAYERED + WS_EX_TRANSPARENT is the cross-process mouse pass-through.
            // HTTRANSPARENT is only an additional safeguard, not the primary mechanism.
            if (m.Msg == 0x0084) { m.Result = new IntPtr(-1); return; }
            if (m.Msg == 0x0021) { m.Result = new IntPtr(3); return; }
            base.WndProc(ref m);
        }
        public void Dispose() {
            if (disposed) return;
            if (Handle != IntPtr.Zero) DestroyHandle();
            disposed = true;
            GC.SuppressFinalize(this);
        }

        // Public pure rendering entry point for the optional Windows self-test.
        // closeArea is in bitmap-local physical pixels, not desktop coordinates.
        public static Bitmap Render(Size size, Rectangle closeArea, string message, string fontName, Color foreground, Color outline) {
            int w = size.Width, h = size.Height;
            if (w < 64 || h < 64 || (long)w * h > 33554432L) throw new ArgumentOutOfRangeException("size", "Unsupported overlay surface size.");
            if (closeArea.Width <= 0 || closeArea.Height <= 0 || !new Rectangle(Point.Empty, size).Contains(closeArea))
                throw new ArgumentException("Close area must be within the screen.", "closeArea");
            if (String.IsNullOrWhiteSpace(message)) throw new ArgumentException("Empty reminder.", "message");
            float shortSide = Math.Min(w, h);
            // Deliberately overscan the four quadrants slightly beyond the screen.
            // Cropping at the monitor edge makes the reminder feel truly full-screen
            // instead of timidly inset, while preserving a narrow center band for
            // the close card.
            float edgeBleed = Math.Max(4f, shortSide * 0.020f);
            float centerGap = Math.Max(2f, shortSide * 0.010f);
            float upperBottom = closeArea.Top - centerGap;
            float lowerTop = closeArea.Bottom + centerGap;
            float cellW = (w + 2 * edgeBleed - centerGap) / 2f;
            float topH = upperBottom + edgeBleed, bottomH = h - lowerTop + edgeBleed;
            if (cellW < 12 || topH < 12 || bottomH < 12) throw new ArgumentException("Not enough room around close area.");
            float stroke = Math.Max(1.5f, shortSide * 0.0042f);
            List<string> elements = new List<string>();
            TextElementEnumerator en = StringInfo.GetTextElementEnumerator(message);
            while (en.MoveNext()) elements.Add(en.GetTextElement());
            List<string> text = new List<string>();
            List<RectangleF> cells = new List<RectangleF>();
            bool four = elements.Count == 4;
            foreach (string element in elements) if (String.IsNullOrWhiteSpace(element)) four = false;
            if (four) {
                text.AddRange(elements);
                cells.Add(new RectangleF(-edgeBleed, -edgeBleed, cellW, topH));
                cells.Add(new RectangleF(w - cellW + edgeBleed, -edgeBleed, cellW, topH));
                cells.Add(new RectangleF(-edgeBleed, lowerTop, cellW, bottomH));
                cells.Add(new RectangleF(w - cellW + edgeBleed, lowerTop, cellW, bottomH));
            } else {
                // Keep arbitrary existing custom messages usable. One or two lines,
                // split only at text-element boundaries, never truncate characters.
                if (elements.Count == 1) {
                    text.Add(message);
                    cells.Add(new RectangleF(-edgeBleed, -edgeBleed, w + 2*edgeBleed, topH));
                } else {
                    int half = (elements.Count + 1) / 2;
                    text.Add(String.Concat(elements.GetRange(0, half).ToArray()));
                    text.Add(String.Concat(elements.GetRange(half, elements.Count-half).ToArray()));
                    cells.Add(new RectangleF(-edgeBleed, -edgeBleed, w + 2*edgeBleed, topH));
                    cells.Add(new RectangleF(-edgeBleed, lowerTop, w + 2*edgeBleed, bottomH));
                }
            }
            Bitmap bitmap = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
            List<GraphicsPath> paths = new List<GraphicsPath>();
            try {
                using (Font font = new Font(fontName, 100f, FontStyle.Bold, GraphicsUnit.Pixel))
                using (FontFamily family = font.FontFamily)
                using (StringFormat format = (StringFormat)StringFormat.GenericTypographic.Clone())
                using (Graphics g = Graphics.FromImage(bitmap))
                using (Pen edge = new Pen(Color.FromArgb(225, outline), stroke))
                using (Brush ink = new SolidBrush(Color.FromArgb(232, foreground))) {
                    g.Clear(Color.Transparent);
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    g.CompositingMode = CompositingMode.SourceOver;
                    edge.LineJoin = LineJoin.Round;
                    // Real glyph ink bounds, not line height or nominal font size.
                    // Use one isotropic scale for all four glyphs: no distortion.
                    float common = Single.PositiveInfinity;
                    for (int i=0; i<text.Count; i++) {
                        GraphicsPath path = new GraphicsPath(); paths.Add(path);
                        path.AddString(text[i], family, (int)font.Style, 100f, PointF.Empty, format);
                        RectangleF b = path.GetBounds();
                        if (b.Width <= 0 || b.Height <= 0) throw new ArgumentException("A reminder line contains no drawable glyphs.");
                        RectangleF c = cells[i];
                        common = Math.Min(common, Math.Min((c.Width-2*stroke)/b.Width, (c.Height-2*stroke)/b.Height));
                    }
                    if (common <= 0 || Single.IsInfinity(common) || Single.IsNaN(common)) throw new InvalidOperationException("Invalid glyph scale.");
                    for (int i=0; i<paths.Count; i++) {
                        GraphicsPath p = paths[i]; RectangleF b = p.GetBounds(); RectangleF c = cells[i];
                        float dx = c.Left + (c.Width-b.Width*common)/2f - b.Left*common;
                        float dy = c.Top + (c.Height-b.Height*common)/2f - b.Top*common;
                        using (Matrix m = new Matrix(common, 0, 0, common, dx, dy)) p.Transform(m);
                        g.DrawPath(edge, p);
                        g.FillPath(ink, p);
                    }
                }
                return bitmap;
            } catch { bitmap.Dispose(); throw; }
            finally { foreach (GraphicsPath p in paths) p.Dispose(); }
        }

        private void Upload(Bitmap bitmap, Point location) {
            // UpdateLayeredWindow expects premultiplied BGRA. Copy the PArgb bytes
            // into an explicit top-down 32-bit DIB rather than GetHbitmap (which
            // can flatten alpha). No native DC/bitmap is retained after upload.
            IntPtr dc = IntPtr.Zero, dib = IntPtr.Zero, previous = IntPtr.Zero, bits;
            try {
                dc = CreateCompatibleDC(IntPtr.Zero);
                if (dc == IntPtr.Zero) throw Failure("CreateCompatibleDC");
                BITMAPINFOHEADER bi = new BITMAPINFOHEADER();
                bi.Size = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
                bi.Width = bitmap.Width; bi.Height = -bitmap.Height; bi.Planes = 1; bi.BitCount = 32;
                dib = CreateDIBSection(dc, ref bi, 0, out bits, IntPtr.Zero, 0);
                if (dib == IntPtr.Zero || bits == IntPtr.Zero) throw Failure("CreateDIBSection");
                previous = SelectObject(dc, dib);
                if (InvalidObject(previous)) throw Failure("SelectObject");
                Rectangle rect = new Rectangle(0, 0, bitmap.Width, bitmap.Height);
                BitmapData data = bitmap.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
                try {
                    int stride = checked(bitmap.Width * 4);
                    byte[] row = new byte[stride];
                    for (int y=0; y<bitmap.Height; y++) {
                        Marshal.Copy(IntPtr.Add(data.Scan0, checked(y*data.Stride)), row, 0, stride);
                        Marshal.Copy(row, 0, IntPtr.Add(bits, checked(y*stride)), stride);
                    }
                } finally { bitmap.UnlockBits(data); }
                POINT dest = new POINT(location.X, location.Y), origin = new POINT(0, 0);
                SIZE size = new SIZE(bitmap.Width, bitmap.Height);
                BLEND blend = new BLEND(); blend.ConstantAlpha=255; blend.AlphaFormat=1;
                if (!UpdateLayeredWindow(Handle, IntPtr.Zero, ref dest, ref size, dc, ref origin, 0, ref blend, ULW_ALPHA))
                    throw Failure("UpdateLayeredWindow");
            } finally {
                if (dc != IntPtr.Zero && !InvalidObject(previous)) SelectObject(dc, previous);
                // Delete DC first if reselect failed; then the DIB is no longer selected.
                if (dc != IntPtr.Zero) DeleteDC(dc);
                if (dib != IntPtr.Zero) DeleteObject(dib);
            }
        }
    }
}
