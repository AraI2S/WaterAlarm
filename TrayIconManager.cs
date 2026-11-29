// MIT License. Reusable WinForms tray icon manager for Windows PowerShell 5.1.
// All calls must be made on the NotifyIcon's owning UI thread.
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace PortableTray {
    public sealed class TrayIconManager : IDisposable {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindow(string className, string windowName);
        [DllImport("user32.dll")]
        private static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32.dll")]
        private static extern uint GetDpiForSystem();
        [DllImport("user32.dll")]
        private static extern int GetSystemMetricsForDpi(int index, uint dpi);

        private readonly NotifyIcon tray;
        private readonly string root;
        private readonly Icon normalIcon, pausedIcon; // borrowed, never disposed here
        private Icon ownedIcon;
        private byte[] png; // last successful image, detached from disk
        private string sourcePath;
        private Size attemptedSize;
        private bool paused, disposed;
        private const int MaxBytes = 32 * 1024 * 1024;
        private const int MaxDimension = 4096;

        public TrayIconManager(NotifyIcon tray, string root, Icon normalIcon, Icon pausedIcon) {
            if (tray == null || normalIcon == null || pausedIcon == null)
                throw new ArgumentNullException("tray/default icon");
            this.tray = tray;
            this.root = root;
            this.normalIcon = normalIcon;
            this.pausedIcon = pausedIcon;
            tray.Icon = normalIcon;
        }

        public bool HasCustomIcon { get { return ownedIcon != null; } }

        public void SetPaused(bool value) {
            EnsureAlive();
            paused = value;
            if (ownedIcon == null) tray.Icon = DefaultIcon;
        }

        private Icon DefaultIcon { get { return paused ? pausedIcon : normalIcon; } }

        private static Size TraySize() {
            // The notification area belongs to the primary Explorer taskbar.
            IntPtr taskbar = FindWindow("Shell_TrayWnd", null);
            uint dpi = taskbar == IntPtr.Zero ? 0 : GetDpiForWindow(taskbar);
            if (dpi == 0) dpi = GetDpiForSystem();
            if (dpi == 0) dpi = 96;
            int w = GetSystemMetricsForDpi(49, dpi); // SM_CXSMICON
            int h = GetSystemMetricsForDpi(50, dpi); // SM_CYSMICON
            return new Size(Math.Max(1, Math.Min(256, w > 0 ? w : 16)),
                            Math.Max(1, Math.Min(256, h > 0 ? h : 16)));
        }

        private static bool Present(string path) {
            // Missing and unreadable are intentionally different outcomes.
            try {
                FileAttributes a = File.GetAttributes(path);
                if ((a & FileAttributes.Directory) != 0)
                    throw new IOException("Icon path is a directory: " + path);
                return true;
            } catch (FileNotFoundException) { return false; }
              catch (DirectoryNotFoundException) { return false; }
        }

        private string ChoosePath() {
            string first = Path.Combine(root, "Icon.png");
            if (Present(first)) return first;
            string second = Path.Combine(root, "Icon");
            return Present(second) ? second : null;
        }

        private static byte[] ReadPng(string path) {
            // Close the file before decoding; no image object holds a disk handle.
            using (FileStream file = new FileStream(path, FileMode.Open, FileAccess.Read,
                                                       FileShare.Read | FileShare.Delete)) {
                long length = file.Length;
                if (length < 33 || length > MaxBytes)
                    throw new InvalidDataException("PNG file length must be 33 bytes to 32 MiB.");
                byte[] bytes = new byte[(int)length];
                int offset = 0;
                while (offset < bytes.Length) {
                    int n = file.Read(bytes, offset, bytes.Length - offset);
                    if (n == 0) throw new EndOfStreamException("PNG changed during reading.");
                    offset += n;
                }
                if (file.ReadByte() != -1) throw new IOException("PNG changed during reading.");
                return bytes;
            }
        }

        private static uint BigEndian(byte[] b, int i) {
            return ((uint)b[i] << 24) | ((uint)b[i+1] << 16) | ((uint)b[i+2] << 8) | b[i+3];
        }

        private static void ValidateHeader(byte[] b) {
            byte[] signature = {137,80,78,71,13,10,26,10};
            if (b == null || b.Length < 33 || b.Length > MaxBytes)
                throw new InvalidDataException("Invalid PNG length.");
            for (int i = 0; i < signature.Length; i++)
                if (b[i] != signature[i]) throw new InvalidDataException("Expected PNG image data.");
            if (BigEndian(b, 8) != 13 || BigEndian(b, 12) != 0x49484452)
                throw new InvalidDataException("Missing PNG IHDR.");
            uint w = BigEndian(b, 16), h = BigEndian(b, 20);
            if (w == 0 || h == 0 || w > MaxDimension || h > MaxDimension)
                throw new InvalidDataException("PNG dimensions must be 1 to 4096 pixels per side.");
        }

        // The public static renderer also allows a Windows-side test without a visible tray.
        public static Icon RenderIcon(byte[] bytes, Size size) {
            ValidateHeader(bytes);
            if (size.Width < 1 || size.Height < 1 || size.Width > 256 || size.Height > 256)
                throw new ArgumentOutOfRangeException("size");
            using (MemoryStream input = new MemoryStream(bytes, false))
            using (Image src = Image.FromStream(input, false, true))
            using (Bitmap canvas = new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb)) {
                if (src.RawFormat.Guid != ImageFormat.Png.Guid)
                    throw new InvalidDataException("Expected PNG image data.");
                using (Graphics g = Graphics.FromImage(canvas)) {
                    g.CompositingMode = CompositingMode.SourceCopy;
                    g.Clear(Color.Transparent);
                    double scale = Math.Min((double)size.Width / src.Width,
                                            (double)size.Height / src.Height);
                    int w = Math.Max(1, Math.Min(size.Width, (int)Math.Round(src.Width * scale)));
                    int h = Math.Max(1, Math.Min(size.Height, (int)Math.Round(src.Height * scale)));
                    int x = (size.Width - w) / 2, y = (size.Height - h) / 2;
                    // Specify pixels explicitly, ignoring any embedded PNG print DPI.
                    g.InterpolationMode = w == src.Width && h == src.Height
                        ? InterpolationMode.NearestNeighbor : InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = PixelOffsetMode.Half;
                    using (ImageAttributes attrs = new ImageAttributes()) {
                        attrs.SetWrapMode(WrapMode.TileFlipXY);
                        g.DrawImage(src, new Rectangle(x,y,w,h), 0,0,src.Width,src.Height,
                                    GraphicsUnit.Pixel, attrs);
                    }
                }
                // Encode a 32-bit DIB-backed ICO IN MEMORY. This preserves straight alpha
                // and includes the legacy 1-bit AND mask. No temporary .ico or GetHicon leak.
                byte[] ico = EncodeIcon(canvas);
                using (MemoryStream stream = new MemoryStream(ico, false)) {
                    Icon icon = new Icon(stream, size.Width, size.Height);
                    try {
                        if (icon.Handle == IntPtr.Zero) throw new InvalidOperationException("Invalid icon handle.");
                        return icon;
                    } catch { icon.Dispose(); throw; }
                }
            }
        }

        private static byte[] EncodeIcon(Bitmap b) {
            int w = b.Width, h = b.Height;
            int maskStride = ((w + 31) / 32) * 4;
            int colorBytes = w * h * 4;
            byte[] mask = new byte[maskStride * h];
            using (MemoryStream ms = new MemoryStream())
            using (BinaryWriter bw = new BinaryWriter(ms)) {
                // ICONDIR + one ICONDIRENTRY
                bw.Write((ushort)0); bw.Write((ushort)1); bw.Write((ushort)1);
                bw.Write((byte)(w == 256 ? 0 : w)); bw.Write((byte)(h == 256 ? 0 : h));
                bw.Write((byte)0); bw.Write((byte)0);
                bw.Write((ushort)1); bw.Write((ushort)32);
                bw.Write(40 + colorBytes + mask.Length); bw.Write(22);
                // BITMAPINFOHEADER; double height = color bitmap + AND bitmap.
                bw.Write(40); bw.Write(w); bw.Write(h * 2);
                bw.Write((ushort)1); bw.Write((ushort)32); bw.Write(0); bw.Write(0);
                bw.Write(0); bw.Write(0); bw.Write(0); bw.Write(0);
                for (int row = 0; row < h; row++) {
                    for (int x = 0; x < w; x++) {
                        Color c = b.GetPixel(x, h - 1 - row);
                        if (c.A == 0) {
                            bw.Write(0); // transparent pixels must also be black for legacy mask
                            mask[row * maskStride + x / 8] |= (byte)(0x80 >> (x % 8));
                        } else {
                            bw.Write(c.B); bw.Write(c.G); bw.Write(c.R); bw.Write(c.A);
                        }
                    }
                }
                bw.Write(mask); bw.Flush();
                return ms.ToArray();
            }
        }

        private void Replace(Icon next, byte[] nextPng, string nextPath, Size size) {
            // Commit only after NotifyIcon accepts the replacement. Never dispose shared defaults.
            Icon old = ownedIcon;
            Icon previous = old ?? DefaultIcon;
            try { tray.Icon = next ?? DefaultIcon; }
            catch {
                try { tray.Icon = previous; } finally { if (next != null) next.Dispose(); }
                throw;
            }
            ownedIcon = next;
            png = nextPng;
            sourcePath = nextPath;
            attemptedSize = size;
            if (old != null) old.Dispose();
        }

        public string Reload() {
            EnsureAlive();
            string path = ChoosePath();
            if (path == null) {
                Replace(null, null, null, Size.Empty);
                return "No Icon.png or Icon; using default tray icon.";
            }
            byte[] candidate = ReadPng(path);
            Size size = TraySize();
            Icon next = RenderIcon(candidate, size);
            Replace(next, candidate, path, size);
            return "Custom tray icon loaded: " + Path.GetFileName(path) + " (" + size.Width + "x" + size.Height + ").";
        }

        public string RefreshDpi() {
            EnsureAlive();
            if (png == null) return null;
            Size size = TraySize();
            if (size == attemptedSize) return null;
            // Avoid retrying/logging the same failing DPI every timer tick.
            // A new DPI or explicit Reload retries; old icon and cached PNG remain intact.
            attemptedSize = size;
            Icon next = RenderIcon(png, size);
            Replace(next, png, sourcePath, size);
            return "Custom tray icon resized for DPI: " + size.Width + "x" + size.Height + ".";
        }

        private void EnsureAlive() {
            if (disposed) throw new ObjectDisposedException("TrayIconManager");
        }

        // Call after disposing NotifyIcon, so Explorer no longer refers to our owned icon.
        public void Dispose() {
            if (disposed) return;
            disposed = true;
            if (ownedIcon != null) { ownedIcon.Dispose(); ownedIcon = null; }
            png = null;
            sourcePath = null;
        }
    }
}
