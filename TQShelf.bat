/*
@echo off
cls
title TQ Shelf Setup
set "DIR=%LOCALAPPDATA%\TQShelf"
set "CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
set "OPT=/nologo /target:winexe /platform:x64 /optimize+ /r:System.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll"
if not exist "%CSC%" goto nocsc
if not exist "%DIR%" mkdir "%DIR%"
echo.
echo   Installing TQ Shelf...
taskkill /im TQShelf.exe /f >nul 2>&1
ping -n 2 127.0.0.1 >nul
copy /y "%~f0" "%DIR%\TQShelf.cs" >nul
"%CSC%" %OPT% /out:"%DIR%\TQShelf.exe" "%DIR%\TQShelf.cs"
if errorlevel 1 goto failed
rem The program draws its own icon, then is built once more with that icon inside it.
start "" /wait "%DIR%\TQShelf.exe" /icon
if not exist "%DIR%\TQShelf.ico" goto run
"%CSC%" %OPT% /win32icon:"%DIR%\TQShelf.ico" /out:"%DIR%\TQShelf2.exe" "%DIR%\TQShelf.cs" >nul 2>&1
if errorlevel 1 goto run
move /y "%DIR%\TQShelf2.exe" "%DIR%\TQShelf.exe" >nul
:run
start "" "%DIR%\TQShelf.exe" /setup
exit /b 0
:nocsc
echo  Could not find the .NET compiler that normally comes with Windows.
pause
exit /b 1
:failed
echo.
echo  Setup failed. Send Claude a photo of this window.
pause
exit /b 1
*/
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("TQ Shelf")]
[assembly: AssemblyProduct("TQ Shelf")]
[assembly: AssemblyCompany("TQ Marketing")]
[assembly: AssemblyCopyright("(c) 2027 TQ Marketing")]
[assembly: AssemblyDescription("Shake the cursor to open a shelf for files")]
[assembly: AssemblyVersion("1.0.0.0")]

static class Native
{
    public delegate IntPtr HookProc(int code, IntPtr w, IntPtr l);
    [StructLayout(LayoutKind.Sequential)]
    public struct SIZE { public int cx, cy; }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr mod, uint thread);
    [DllImport("user32.dll")]
    public static extern bool UnhookWindowsHookEx(IntPtr h);
    [DllImport("user32.dll")]
    public static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr GetModuleHandle(string name);
    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr h, int id);
    [DllImport("user32.dll")]
    public static extern bool ReleaseCapture();
    [DllImport("user32.dll")]
    public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    [DllImport("gdi32.dll")]
    public static extern bool DeleteObject(IntPtr h);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    public static extern void SHCreateItemFromParsingName(string path, IntPtr bc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory item);

    [DllImport("gdi32.dll")]
    static extern IntPtr AddFontMemResourceEx(IntPtr data, int size, IntPtr reserved, out int count);
    public static void AddFont(IntPtr data, int size)
    {
        int n;
        AddFontMemResourceEx(data, size, IntPtr.Zero, out n);
    }
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int value, int size);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
    static extern int SetWindowTheme(IntPtr h, string app, string ids);
    public static void Theme(IntPtr h, string name)
    {
        try { SetWindowTheme(h, name, null); } catch (Exception) { }
    }
    public static void Dwm(IntPtr h, int attr, int value)
    {
        try { DwmSetWindowAttribute(h, attr, ref value, 4); } catch (Exception) { }
    }
}

[ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IShellItemImageFactory
{
    [PreserveSig]
    int GetImage(Native.SIZE size, int flags, out IntPtr bitmap);
}

// One thing on the shelf. Everything is a real file or folder; text and links are saved as small files too,
// so they can be dragged into folders as well as into chats and emails.
class ShelfItem
{
    public string Path;
    public string Text;      // set for text and links
    public bool Ours;        // lives in the shelf's own folder, and goes when it's removed
    public Bitmap Thumb;
    public bool Busy, Selected, Asked;
    public bool IsFolder { get { return Directory.Exists(Path); } }
    public bool Exists { get { return File.Exists(Path) || Directory.Exists(Path); } }
    public string Ext { get { return System.IO.Path.GetExtension(Path).ToLowerInvariant(); } }
    public string Name
    {
        get
        {
            if (Text != null)
            {
                string t = Text.Trim().Replace("\r", " ").Replace("\n", " ").Replace("\t", " ");
                return t.Length > 80 ? t.Substring(0, 80) : t;
            }
            string n = System.IO.Path.GetFileName(Path.TrimEnd('\\'));
            return n == "" ? Path : n;
        }
    }
}

// The shelf's contents, kept between restarts.
static class Shelf
{
    public static readonly string Dir = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TQShelf");
    public static string Items { get { return System.IO.Path.Combine(Dir, "Items"); } }
    static string ListFile { get { return System.IO.Path.Combine(Dir, "shelf.txt"); } }
    public static readonly List<ShelfItem> All = new List<ShelfItem>();
    public static Action Changed;

    static void Tell() { if (Changed != null) Changed(); }

    public static void Load()
    {
        try
        {
            if (!File.Exists(ListFile)) return;
            foreach (string line in File.ReadAllLines(ListFile))
            {
                string[] p = line.Split('\t');
                if (p.Length < 3) continue;
                ShelfItem i = new ShelfItem { Path = p[2], Ours = p[1] == "1" };
                if (!i.Exists) continue;
                if (p[0] == "T") try { i.Text = File.ReadAllText(i.Path); } catch (Exception) { }
                All.Add(i);
            }
        }
        catch (Exception) { }
    }
    public static void Save()
    {
        try
        {
            Directory.CreateDirectory(Dir);
            List<string> lines = new List<string>();
            foreach (ShelfItem i in All) lines.Add((i.Text != null ? "T" : "F") + "\t" + (i.Ours ? "1" : "0") + "\t" + i.Path);
            File.WriteAllLines(ListFile, lines.ToArray());
        }
        catch (Exception) { }
    }

    public static ShelfItem AddFile(string path, bool ours)
    {
        if (string.IsNullOrEmpty(path)) return null;
        try { path = System.IO.Path.GetFullPath(path); } catch (Exception) { return null; }
        ShelfItem old = All.Find(delegate(ShelfItem x) { return string.Equals(x.Path, path, StringComparison.OrdinalIgnoreCase); });
        if (old != null) return old;
        ShelfItem i = new ShelfItem { Path = path, Ours = ours };
        if (!i.Exists) return null;
        All.Add(i);
        Save();
        Tell();
        return i;
    }

    public static ShelfItem AddText(string text)
    {
        if (string.IsNullOrEmpty(text) || text.Trim() == "") return null;
        text = text.Trim();
        Directory.CreateDirectory(Items);
        bool link = !text.Contains("\n") && (text.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || text.StartsWith("https://", StringComparison.OrdinalIgnoreCase));
        string path;
        if (link)
        {
            string host = "Link";
            try { host = new Uri(text).Host; if (host.StartsWith("www.")) host = host.Substring(4); } catch (Exception) { }
            path = Unique(Items, Safe(host), ".url");
            File.WriteAllText(path, "[InternetShortcut]\r\nURL=" + text + "\r\n");
        }
        else
        {
            string words = text.Replace("\r", " ").Replace("\n", " ");
            if (words.Length > 30) words = words.Substring(0, 30).Trim();
            path = Unique(Items, "Text - " + Safe(words), ".txt");
            File.WriteAllText(path, text, Encoding.UTF8);
        }
        ShelfItem i = new ShelfItem { Path = path, Ours = true, Text = text };
        All.Add(i);
        Save();
        Tell();
        return i;
    }

    public static ShelfItem AddPicture(Image picture)
    {
        Directory.CreateDirectory(Items);
        string path = Unique(Items, "Picture " + DateTime.Now.ToString("d MMM HH.mm"), ".png");
        picture.Save(path, ImageFormat.Png);
        return AddFile(path, true);
    }

    public static void Remove(IEnumerable<ShelfItem> items)
    {
        foreach (ShelfItem i in new List<ShelfItem>(items))
        {
            All.Remove(i);
            if (i.Ours) try { if (i.IsFolder) Directory.Delete(i.Path, true); else File.Delete(i.Path); } catch (Exception) { }
            if (i.Thumb != null) { i.Thumb.Dispose(); i.Thumb = null; }
            i.Asked = false;
        }
        Save();
        Tell();
    }
    // Items whose file was moved or deleted elsewhere.
    public static bool Tidy()
    {
        List<ShelfItem> gone = All.FindAll(delegate(ShelfItem i) { return !i.Exists; });
        if (gone.Count == 0) return false;
        Remove(gone);
        return true;
    }

    public static string Safe(string name)
    {
        foreach (char c in System.IO.Path.GetInvalidFileNameChars()) name = name.Replace(c, ' ');
        name = name.Trim().TrimEnd('.');
        return name == "" ? "Item" : name;
    }
    public static string Unique(string folder, string name, string ext)
    {
        string p = System.IO.Path.Combine(folder, name + ext);
        for (int n = 2; File.Exists(p) || Directory.Exists(p); n++) p = System.IO.Path.Combine(folder, name + " (" + n + ")" + ext);
        return p;
    }
}

// Explorer-quality pictures of files: photos, PDFs and videos show their contents, everything else its icon.
static class Thumbs
{
    public static Bitmap Make(string path, int size)
    {
        IShellItemImageFactory f = null;
        IntPtr h = IntPtr.Zero;
        try
        {
            Native.SHCreateItemFromParsingName(path, IntPtr.Zero, typeof(IShellItemImageFactory).GUID, out f);
            Native.SIZE s; s.cx = size; s.cy = size;
            if (f.GetImage(s, 0, out h) != 0 || h == IntPtr.Zero) return Fallback(path);
            using (Bitmap raw = Image.FromHbitmap(h))
            {
                if (Image.GetPixelFormatSize(raw.PixelFormat) < 32) return new Bitmap(raw);
                Rectangle r = new Rectangle(0, 0, raw.Width, raw.Height);
                BitmapData d = raw.LockBits(r, ImageLockMode.ReadOnly, raw.PixelFormat);
                try
                {
                    // Rows can be stored bottom-up, with the first row last in memory.
                    IntPtr start = d.Stride < 0 ? new IntPtr(d.Scan0.ToInt64() + (long)d.Stride * (d.Height - 1)) : d.Scan0;
                    byte[] bytes = new byte[Math.Abs(d.Stride) * d.Height];
                    Marshal.Copy(start, bytes, 0, bytes.Length);
                    bool alpha = false;
                    for (int i = 3; i < bytes.Length; i += 4) if (bytes[i] != 0) { alpha = true; break; }
                    using (Bitmap b = new Bitmap(d.Width, d.Height, d.Stride, alpha ? PixelFormat.Format32bppPArgb : PixelFormat.Format32bppRgb, d.Scan0))
                        return new Bitmap(b);
                }
                finally { raw.UnlockBits(d); }
            }
        }
        catch (Exception) { return Fallback(path); }
        finally
        {
            if (h != IntPtr.Zero) Native.DeleteObject(h);
            if (f != null) Marshal.ReleaseComObject(f);
        }
    }
    static Bitmap Fallback(string path)
    {
        try { using (Icon i = Icon.ExtractAssociatedIcon(path)) return i.ToBitmap(); } catch (Exception) { return null; }
    }
}

// Converting, with nothing extra to install: pictures and PDFs are done here,
// Word, Excel and PowerPoint files by the Microsoft Office already on the laptop.
static class Converter
{
    public static readonly string[] Pictures = { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff", ".ico" };
    public static readonly string[] WordFiles = { ".doc", ".docx", ".rtf", ".odt", ".txt" };
    public static readonly string[] ExcelFiles = { ".xls", ".xlsx", ".xlsm", ".csv", ".ods" };
    public static readonly string[] SlideFiles = { ".ppt", ".pptx", ".odp" };
    public static bool IsPicture(ShelfItem i) { return !i.IsFolder && Array.IndexOf(Pictures, i.Ext) >= 0; }

    static int word = -1, excel = -1, slides = -1;
    static bool Has(ref int cache, string prog) { if (cache < 0) cache = Type.GetTypeFromProgID(prog) != null ? 1 : 0; return cache == 1; }
    public static bool HasWord { get { return Has(ref word, "Word.Application"); } }
    public static bool HasExcel { get { return Has(ref excel, "Excel.Application"); } }
    public static bool HasPowerPoint { get { return Has(ref slides, "PowerPoint.Application"); } }

    public static bool CanPdf(ShelfItem i)
    {
        if (i.IsFolder || i.Text != null) return i.Text != null && i.Ext == ".txt" && HasWord;
        string e = i.Ext;
        if (e == ".pdf") return false;
        return IsPicture(i) || (Array.IndexOf(WordFiles, e) >= 0 && HasWord) || (Array.IndexOf(ExcelFiles, e) >= 0 && HasExcel) || (Array.IndexOf(SlideFiles, e) >= 0 && HasPowerPoint);
    }

    // Where a converted copy goes: beside the original, or Downloads for things that live on the shelf.
    public static string Folder(ShelfItem i)
    {
        string dir = System.IO.Path.GetDirectoryName(i.Path.TrimEnd('\\'));
        if (i.Ours || dir == null || !Writable(dir)) dir = Downloads;
        return dir;
    }
    public static string Downloads
    {
        get
        {
            string d = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            if (!Directory.Exists(d)) d = Environment.GetFolderPath(Environment.SpecialFolder.Desktop);
            return d;
        }
    }
    static bool Writable(string dir)
    {
        try
        {
            string t = System.IO.Path.Combine(dir, ".tqshelf-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            File.WriteAllText(t, "");
            File.Delete(t);
            return true;
        }
        catch (Exception) { return false; }
    }
    static string Stem(ShelfItem i) { return System.IO.Path.GetFileNameWithoutExtension(i.Path.TrimEnd('\\')); }

    // ----- pictures -----
    public static Bitmap Load(string path)
    {
        byte[] data = File.ReadAllBytes(path);
        using (MemoryStream m = new MemoryStream(data))
        using (Image i = Image.FromStream(m))
        {
            Bitmap b = new Bitmap(i.Width, i.Height, PixelFormat.Format32bppArgb);
            b.SetResolution(96, 96);
            using (Graphics g = Graphics.FromImage(b)) g.DrawImage(i, 0, 0, i.Width, i.Height);
            if (Array.IndexOf(i.PropertyIdList, 0x0112) >= 0)   // phone photos say which way up they are
            {
                int o = BitConverter.ToUInt16(i.GetPropertyItem(0x0112).Value, 0);
                RotateFlipType[] turn = { RotateFlipType.RotateNoneFlipNone, RotateFlipType.RotateNoneFlipNone, RotateFlipType.RotateNoneFlipX, RotateFlipType.Rotate180FlipNone,
                    RotateFlipType.Rotate180FlipX, RotateFlipType.Rotate90FlipX, RotateFlipType.Rotate90FlipNone, RotateFlipType.Rotate270FlipX, RotateFlipType.Rotate270FlipNone };
                if (o > 0 && o < turn.Length) b.RotateFlip(turn[o]);
            }
            return b;
        }
    }
    // JPG and PDF have no see-through parts, so those go white.
    static Bitmap OnWhite(Image i, int w, int h)
    {
        Bitmap b = new Bitmap(w, h, PixelFormat.Format24bppRgb);
        b.SetResolution(96, 96);
        using (Graphics g = Graphics.FromImage(b))
        {
            g.Clear(Color.White);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.DrawImage(i, 0, 0, w, h);
        }
        return b;
    }
    static byte[] Jpeg(Image i, long quality)
    {
        ImageCodecInfo codec = Array.Find(ImageCodecInfo.GetImageEncoders(), delegate(ImageCodecInfo c) { return c.FormatID == ImageFormat.Jpeg.Guid; });
        using (EncoderParameters p = new EncoderParameters(1))
        using (MemoryStream m = new MemoryStream())
        {
            p.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
            i.Save(m, codec, p);
            return m.ToArray();
        }
    }
    public static string ToJpg(ShelfItem i)
    {
        string o = Shelf.Unique(Folder(i), Stem(i), ".jpg");
        using (Bitmap b = Load(i.Path)) using (Bitmap w = OnWhite(b, b.Width, b.Height)) File.WriteAllBytes(o, Jpeg(w, 92));
        return o;
    }
    public static string ToPng(ShelfItem i)
    {
        string o = Shelf.Unique(Folder(i), Stem(i), ".png");
        using (Bitmap b = Load(i.Path)) b.Save(o, ImageFormat.Png);
        return o;
    }
    // Small enough for WhatsApp and email, still sharp on a phone.
    public static string Smaller(ShelfItem i)
    {
        string o = Shelf.Unique(Folder(i), Stem(i) + " (smaller)", ".jpg");
        using (Bitmap b = Load(i.Path))
        {
            double k = Math.Min(1.0, 1600.0 / Math.Max(b.Width, b.Height));
            using (Bitmap w = OnWhite(b, Math.Max(1, (int)Math.Round(b.Width * k)), Math.Max(1, (int)Math.Round(b.Height * k))))
                File.WriteAllBytes(o, Jpeg(w, 80));
        }
        return o;
    }

    // ----- PDF -----
    public static string ToPdf(ShelfItem i)
    {
        string o = Shelf.Unique(Folder(i), i.Text != null ? "Text" : Stem(i), ".pdf");
        if (IsPicture(i)) { PicturesPdf(new List<ShelfItem> { i }, o); return o; }
        string e = i.Ext;
        if (Array.IndexOf(WordFiles, e) >= 0) WordPdf(i.Path, o);
        else if (Array.IndexOf(ExcelFiles, e) >= 0) ExcelPdf(i.Path, o);
        else SlidesPdf(i.Path, o);
        if (!File.Exists(o)) throw new IOException("Office didn't make the PDF");
        return o;
    }
    public static string OnePdf(List<ShelfItem> pictures)
    {
        string o = Shelf.Unique(Folder(pictures[0]), pictures.Count == 1 ? Stem(pictures[0]) : Stem(pictures[0]) + " and " + (pictures.Count - 1) + " more", ".pdf");
        PicturesPdf(pictures, o);
        return o;
    }

    // A plain PDF with one picture per A4 page, turned to suit the picture.
    public static void PicturesPdf(List<ShelfItem> pictures, string path)
    {
        System.Globalization.CultureInfo inv = System.Globalization.CultureInfo.InvariantCulture;
        using (FileStream f = File.Create(path))
        {
            List<long> at = new List<long>();
            Action<string> put = delegate(string s) { byte[] b = Encoding.ASCII.GetBytes(s); f.Write(b, 0, b.Length); };
            Action<int> open = delegate(int n) { while (at.Count < n) at.Add(0); at[n - 1] = f.Position; put(n + " 0 obj\n"); };
            put("%PDF-1.4\n%\u00E2\u00E3\u00CF\u00D3\n");
            int count = pictures.Count;
            open(1); put("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
            StringBuilder kids = new StringBuilder();
            for (int p = 0; p < count; p++) kids.Append(3 + 3 * p).Append(" 0 R ");
            open(2); put("<< /Type /Pages /Kids [" + kids + "] /Count " + count + " >>\nendobj\n");
            for (int p = 0; p < count; p++)
            {
                int page = 3 + 3 * p, content = page + 1, image = page + 2;
                byte[] jpg; int w, h;
                using (Bitmap b = Load(pictures[p].Path))
                using (Bitmap white = OnWhite(b, b.Width, b.Height))
                {
                    w = white.Width; h = white.Height;
                    jpg = Jpeg(white, 90);
                }
                double pw = 595.28, ph = 841.89, m = 18;
                if (w > h) { double t = pw; pw = ph; ph = t; }
                double k = Math.Min((pw - 2 * m) / w, (ph - 2 * m) / h), dw = w * k, dh = h * k, dx = (pw - dw) / 2, dy = (ph - dh) / 2;
                string draw = string.Format(inv, "q {0:0.##} 0 0 {1:0.##} {2:0.##} {3:0.##} cm /Im0 Do Q\n", dw, dh, dx, dy);
                open(page);
                put(string.Format(inv, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {0:0.##} {1:0.##}] /Resources << /XObject << /Im0 {2} 0 R >> >> /Contents {3} 0 R >>\nendobj\n", pw, ph, image, content));
                open(content);
                put("<< /Length " + draw.Length + " >>\nstream\n" + draw + "endstream\nendobj\n");
                open(image);
                put("<< /Type /XObject /Subtype /Image /Width " + w + " /Height " + h + " /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length " + jpg.Length + " >>\nstream\n");
                f.Write(jpg, 0, jpg.Length);
                put("\nendstream\nendobj\n");
            }
            long xref = f.Position;
            StringBuilder x = new StringBuilder();
            x.Append("xref\n0 ").Append(at.Count + 1).Append("\n0000000000 65535 f \n");
            foreach (long a in at) x.Append(a.ToString("0000000000")).Append(" 00000 n \n");
            x.Append("trailer\n<< /Size ").Append(at.Count + 1).Append(" /Root 1 0 R >>\nstartxref\n").Append(xref).Append("\n%%EOF\n");
            put(x.ToString());
        }
    }

    // Office is driven without showing it, and closed again afterwards.
    static object Call(object o, string name, params object[] args) { return o.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, o, args); }
    static object Get(object o, string name) { return o.GetType().InvokeMember(name, BindingFlags.GetProperty, null, o, null); }
    static void Set(object o, string name, object v) { try { o.GetType().InvokeMember(name, BindingFlags.SetProperty, null, o, new object[] { v }); } catch (Exception) { } }
    static void Free(object o) { if (o != null) try { Marshal.FinalReleaseComObject(o); } catch (Exception) { } }
    static void WordPdf(string file, string pdf)
    {
        object app = null, docs = null, doc = null;
        try
        {
            app = Activator.CreateInstance(Type.GetTypeFromProgID("Word.Application"));
            Set(app, "Visible", false);
            Set(app, "DisplayAlerts", 0);
            docs = Get(app, "Documents");
            doc = Call(docs, "Open", file, false, true, false);
            Call(doc, "ExportAsFixedFormat", pdf, 17);
            Call(doc, "Close", false);
        }
        finally
        {
            Free(doc); Free(docs);
            if (app != null) try { Call(app, "Quit", false); } catch (Exception) { }
            Free(app);
        }
    }
    static void ExcelPdf(string file, string pdf)
    {
        object app = null, books = null, book = null;
        try
        {
            app = Activator.CreateInstance(Type.GetTypeFromProgID("Excel.Application"));
            Set(app, "Visible", false);
            Set(app, "DisplayAlerts", false);
            books = Get(app, "Workbooks");
            book = Call(books, "Open", file, 0, true);
            Call(book, "ExportAsFixedFormat", 0, pdf);
            Call(book, "Close", false);
        }
        finally
        {
            Free(book); Free(books);
            if (app != null) try { Call(app, "Quit"); } catch (Exception) { }
            Free(app);
        }
    }
    static void SlidesPdf(string file, string pdf)
    {
        object app = null, all = null, show = null;
        try
        {
            app = Activator.CreateInstance(Type.GetTypeFromProgID("PowerPoint.Application"));
            all = Get(app, "Presentations");
            show = Call(all, "Open", file, -1, 0, 0);
            Call(show, "SaveAs", pdf, 32);
            Call(show, "Close");
        }
        finally
        {
            Free(show); Free(all);
            if (app != null) try { Call(app, "Quit"); } catch (Exception) { }
            Free(app);
        }
    }

    // ----- zip -----
    public static string Zip(List<ShelfItem> items)
    {
        string name = items.Count == 1 ? items[0].Name : "Shelf files";
        if (items.Count == 1 && !items[0].IsFolder) name = Stem(items[0]);
        string o = Shelf.Unique(Folder(items[0]), Shelf.Safe(name), ".zip");
        using (ZipArchive z = ZipFile.Open(o, ZipArchiveMode.Create))
            foreach (ShelfItem i in items)
            {
                if (i.IsFolder)
                {
                    string root = i.Path.TrimEnd('\\');
                    string top = System.IO.Path.GetFileName(root);
                    foreach (string f in Directory.GetFiles(root, "*", SearchOption.AllDirectories))
                        z.CreateEntryFromFile(f, (top + f.Substring(root.Length)).Replace('\\', '/'));
                }
                else z.CreateEntryFromFile(i.Path, System.IO.Path.GetFileName(i.Path));
            }
        return o;
    }
}

// Colours, fonts and shapes shared by every window (the same as EdgeSwipe and TQ Flyouts).
static class Ui
{
    public static Color Back, Card, Border, Hover, Text, Muted, Track, Accent, Solid, OnAccent;   // Accent: text and highlights. Solid: anything filled in (team app's --accent-fill).
    public static float Scale = 1;

    // TQ Marketing colours, matching the team app. Always dark.
    static Ui()
    {
        Back = Color.FromArgb(0x0A, 0x0E, 0x0F);
        Card = Color.FromArgb(0x11, 0x18, 0x19);
        Border = Color.FromArgb(0x1E, 0x2B, 0x2D);
        Hover = Color.FromArgb(0x1C, 0x29, 0x2B);
        Text = Color.FromArgb(0xEE, 0xF5, 0xF4);
        Muted = Color.FromArgb(0x93, 0xA8, 0xA7);
        Track = Color.FromArgb(0x3A, 0x4E, 0x50);
        Accent = Color.FromArgb(0x2D, 0xD4, 0xBF);
        Solid = Color.FromArgb(0x14, 0xB8, 0xA6);
        OnAccent = Color.FromArgb(0x03, 0x24, 0x21);
    }

    public static int S(double v) { return (int)Math.Round(v * Scale); }
    // DM Sans, the team app's font, is carried inside the program so nothing needs installing.
    static readonly System.Drawing.Text.PrivateFontCollection fonts = new System.Drawing.Text.PrivateFontCollection();
    static FontFamily body, strong;
    static FontFamily LoadFont(string data, string name, string fallback)
    {
        try
        {
            byte[] b = Convert.FromBase64String(data);
            IntPtr p = Marshal.AllocCoTaskMem(b.Length);   // must stay allocated while the font is in use
            Marshal.Copy(b, 0, p, b.Length);
            fonts.AddMemoryFont(p, b.Length);
            Native.AddFont(p, b.Length);
            foreach (FontFamily f in fonts.Families) if (f.Name == name) return f;
        }
        catch (Exception) { }
        try { return new FontFamily(fallback); } catch (ArgumentException) { return FontFamily.GenericSansSerif; }
    }
    public static Font Font(float px, bool bold)
    {
        if (body == null)
        {
            body = LoadFont(DmSans.Regular, "DM Sans", "Segoe UI");
            strong = LoadFont(DmSans.SemiBold, "DM Sans SemiBold", "Segoe UI Semibold");
        }
        return new Font(bold ? strong : body, px * Scale, FontStyle.Regular, GraphicsUnit.Pixel);
    }
    public static Color Mix(Color a, Color b, float t)
    {
        t = Math.Max(0, Math.Min(1, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    public static void Smooth(Graphics g)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
    }
    public static GraphicsPath Round(float x, float y, float w, float h, float r)
    {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(r * 2, Math.Min(w, h));
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    public static void Fill(Graphics g, Color c, float x, float y, float w, float h, float r)
    {
        if (w <= 0 || h <= 0) return;
        using (GraphicsPath p = Round(x, y, w, h, r)) using (SolidBrush b = new SolidBrush(c)) g.FillPath(b, p);
    }
    public static void Panel(Graphics g, float w, float h, float r)
    {
        float t = Math.Max(1, (float)Math.Floor(Scale));
        Fill(g, Border, 0, 0, w, h, r);
        Fill(g, Card, t, t, w - 2 * t, h - 2 * t, r - t);
    }
    public static void Write(Graphics g, string s, Font f, Color c, Rectangle r, TextFormatFlags align)
    {
        TextRenderer.DrawText(g, s, f, r, c, align | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
    }

    // App icon: an open box with an arrow dropping in, in the TQ logo's style (metallic teal double line on a dark green glow).
    // Same family as TQ Flyouts' F and EdgeSwipe's S.
    public static void Logo(Graphics g, float x, float y, float n)
    {
        GraphicsState st = g.Save();
        Smooth(g);
        g.TranslateTransform(x, y);
        g.ScaleTransform(n / 100f, n / 100f);
        float px = 100f / n;   // one screen pixel, in icon units
        using (GraphicsPath tile = Round(0, 0, 100, 100, 22))
        {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(0x06, 0x09, 0x08))) g.FillPath(b, tile);
            using (GraphicsPath glow = new GraphicsPath())
            {
                glow.AddEllipse(50 - 60, 50 - 60, 120, 120);
                using (PathGradientBrush b = new PathGradientBrush(glow))
                {
                    ColorBlend k = new ColorBlend();
                    k.Positions = new float[] { 0, 0.6f, 1 };   // from the outside in
                    k.Colors = new Color[] { Color.FromArgb(0x06, 0x09, 0x08), Color.FromArgb(0x07, 0x1A, 0x14), Color.FromArgb(0x09, 0x34, 0x26) };
                    b.InterpolationColors = k;
                    Region keep = g.Clip; g.SetClip(tile, CombineMode.Intersect);
                    g.FillPath(b, glow);
                    g.Clip = keep; keep.Dispose();
                }
            }
            using (Pen edge = new Pen(Color.FromArgb(0x59, 0x7F, 0xB5, 0xAF), Math.Max(px, 1.2f))) g.DrawPath(edge, tile);
        }
        float w = n >= 48 ? 13 : 16;
        using (GraphicsPath box = new GraphicsPath())
        using (GraphicsPath arrow = new GraphicsPath())
        {
            box.AddLines(new PointF[] { new PointF(25, 44), new PointF(25, 77), new PointF(75, 77), new PointF(75, 44) });
            arrow.AddLine(50, 16, 50, 55);
            arrow.StartFigure();
            arrow.AddLines(new PointF[] { new PointF(37, 43), new PointF(50, 56), new PointF(63, 43) });
            Metal(g, box, w, n >= 48);
            Metal(g, arrow, w * 0.78f, false);
        }
        g.Restore(st);
    }
    static void Metal(Graphics g, GraphicsPath p, float w, bool groove)
    {
        using (Pen dark = new Pen(Color.FromArgb(0x8C, 0, 0, 0), w + 1.6f)) { dark.LineJoin = LineJoin.Miter; g.DrawPath(dark, p); }
        using (LinearGradientBrush b = new LinearGradientBrush(new PointF(20, 15), new PointF(80, 90), Color.White, Color.White))
        {
            ColorBlend k = new ColorBlend();
            k.Positions = new float[] { 0, 0.22f, 0.45f, 0.62f, 0.82f, 1 };
            k.Colors = new Color[] { Color.FromArgb(0xD6, 0xF2, 0xEE), Color.FromArgb(0x8C, 0xC3, 0xBD), Color.FromArgb(0x4C, 0x7C, 0x77),
                Color.FromArgb(0xA9, 0xD8, 0xD2), Color.FromArgb(0x5F, 0x93, 0x8D), Color.FromArgb(0x35, 0x60, 0x5B) };
            b.InterpolationColors = k;   // set before the pen is made: a pen copies its brush
            using (Pen metal = new Pen(b, w)) { metal.LineJoin = LineJoin.Miter; g.DrawPath(metal, p); }
        }
        if (groove) using (Pen line = new Pen(Color.FromArgb(0x07, 0x22, 0x1A), 3.2f)) { line.LineJoin = LineJoin.Miter; g.DrawPath(line, p); }   // the double line
    }
    public static Bitmap LogoBitmap(int n)
    {
        Bitmap b = new Bitmap(n, n, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(b)) Logo(g, 0, 0, n);   // drawn fresh at each size, so small icons stay sharp
        return b;
    }
    public static Icon LogoIcon(int n)
    {
        using (Bitmap b = LogoBitmap(n))
        {
            IntPtr h = b.GetHicon();
            using (Icon i = Icon.FromHandle(h)) { Icon copy = (Icon)i.Clone(); return copy; }
        }
    }
    public static void SaveIco(string file)
    {
        int[] sizes = { 16, 20, 24, 32, 40, 48, 256 };
        List<byte[]> images = new List<byte[]>();
        foreach (int n in sizes)
            using (Bitmap b = LogoBitmap(n)) using (MemoryStream m = new MemoryStream())
            {
                if (n == 256) b.Save(m, ImageFormat.Png);
                else
                {
                    BinaryWriter w = new BinaryWriter(m);
                    int mask = (n + 31) / 32 * 4 * n;
                    w.Write(40); w.Write(n); w.Write(n * 2); w.Write((short)1); w.Write((short)32);
                    w.Write(0); w.Write(n * n * 4 + mask); w.Write(0); w.Write(0); w.Write(0); w.Write(0);
                    for (int y = n - 1; y >= 0; y--) for (int x = 0; x < n; x++) w.Write(b.GetPixel(x, y).ToArgb());
                    w.Write(new byte[mask]);
                    w.Flush();
                }
                images.Add(m.ToArray());
            }
        using (BinaryWriter w = new BinaryWriter(File.Create(file)))
        {
            w.Write((short)0); w.Write((short)1); w.Write((short)sizes.Length);
            int at = 6 + 16 * sizes.Length;
            for (int i = 0; i < sizes.Length; i++)
            {
                byte n = (byte)(sizes[i] == 256 ? 0 : sizes[i]);
                w.Write(n); w.Write(n); w.Write((short)0); w.Write((short)1); w.Write((short)32);
                w.Write(images[i].Length); w.Write(at);
                at += images[i].Length;
            }
            foreach (byte[] b in images) w.Write(b);
        }
    }
}

// DM Sans, SIL Open Font License 1.1, Copyright 2014 The DM Sans Project Authors (https://github.com/googlefonts/dm-fonts).
// Cut down to Western European letters. Licence: https://openfontlicense.org
static class DmSans
{
    public const string Regular =
        "AAEAAAAOAIAAAwBgR0RFRhFvDroAAFbYAAAAukdQT1MF07X3AABXlAAALmBHU1VCIrQm/gAAhfQAAABeT1MvMmEa9XEAAAFoAAAAYGNtYXBJpeq4AAAHUAAAAyhnYXNwAAAAEAAAVtAAAAAIZ2x5Zsw0M7UAAA1AAABFPGhlYWQqzd9dAAAA7AAAADZoaGVhB8YDLAAAASQAAAAkaG10eKw5OW0AAAHIAAAFiGxvY2GyNqEHAAAKeAAAAsZtYXhwAXEAtwAAAUgAAAAgbmFtZWM0itMAAFJ8AAAENHBvc3T/nwAyAABWsAAAACAAAQAAAAQBBhvf36hfDzz1AAMD6AAAAADgeSBwAAAAAOdXekH/wv78BCEDxwAAAAYAAgAAAAAAAAABAAAD4P7KAAAEWv/C/qUEIQABAAAAAAAAAAAAAAAAAAABYgABAAABYgBVAAYAYAAFAAEAAAAAAAAAAAAAAAAAAwABAAQCJwGQAAUAAAKKAlgAAABLAooCWAAAAV4AMgEvAAAAAAAAAAAAAAAAgAAABwAAAAoAAAAAAAAAAEdPT0cAwAAgISID4P7KAAAD9AE2AAAAkwAAAAAB+AK8AAAAIAAYAicASwKYAB4CmAAeApgAHgKYAB4CmAAeApgAHgKYAB4CmAAeApgAHgKYAB4DkAAeAlsASwLNADACzQAwAs0AMALNADACzQAwArAASwKwAEsCxQAIAsUACAI1AEsCNQBLAjUASwI1AEsCNQBLAjUASwI1AEsCNQBLAjUASwI1AEsCFwBLAvYAMAL2ADAC9gAwAvYAMAKpAEsC7QAoAOoASwK3AEsA6gAKAOr/6QDq/+wA6v/0AOoAQwDqAAoA6v/HAOr/4QDq/+gB9QAcAkgASwJIAEsCDwBLAg8AEAIPAEsCDwBLAg8ASwIpABQDSQBLArMASwKzAEsCswBLArMASwKzAEsCswBLAwYAMAMGADADBgAwAwYAMAMGADADBgAwAwYAMAMG" +
        "ADADCAAiAwYAMARaADACRABLAkQASwMGADACUgBLAlIASwJSAEsCUgBLAkQALQJEAC0CRAAtAkQALQIxAB4CMQAeAjEAHgKPAEQCjwBEAo8ARAKPAEQCjwBEAo8ARAKPAEQCjwBEAo8ARAKPAEQCjwBEAp0AFgPIABsDyAAbAlsAJgJEABQCRAAUAkQAFAJEABQCHQAtAh0ALQIdAC0CHQAtAiAAMwIgADMCIAAzAiAAMwIgADMCIAAzAiAAMwIgADMCIAAzAiAAMwOSADMCcgBGAjwAMQI8ADECPAAxAjwAMQI8ADECcwAxAsUAMQKjADECawAxAjgAMQI4ADECOAAxAjgAMQI4ADECOAAxAjgAMQI4ADECOAAxAjgAMQFUABUCLgAmAi4AJgIuACYCLgAmAj8ARgJuACgA8AA+AN8ARgDfAAUA3//kAN//5wDf/+8A3wAFAN//wgDf/9wA3//ZAb8APgDz/+UB+ABGAfgARgDfAEYA3wAFATIARgDfAEABZgBGAPsACQN7AEYCPgBGAj4ARgI+AEYCPgBGAj4ARgI+AEYCUQAxAlEAMQJRADECUQAxAlEAMQJRADECUQAxAlEAMQJVACgCUQAxA9MAMQJyAEYCcgBGAnMAMQFyAEYBcgBGAXIARgFyAEEB9gArAfYAKwH2ACsB9gArApMARwGIACIBiAAiAYgAIgI9AD0CPQA9Aj0APQI9AD0CPQA9Aj0APQI9AD0CPQA9Aj0APQI9AD0CPQA9Ag8AGAL7ABgC+wAYAfAAFAIsABUCLAAVAiwAFQIsABUBygAkAcoAJAHKACQBygAkAjMAFQIzABUB3gAzAcoAMQKsADABOAAgAkAAQAJPADMCXwAlAmIAQQJ0ADcCFgAbAmAAQAJ0AD8Br//oAukAHALCABwDLAAaAMwAHAFKACEBSgAaAUEAFQEKAAABCgAAAMYAKgC2AAQAygAqAOMAGAI2ACoA+gBEAPoARAIMACMCDAAt" +
        "AMYAKgFoADwB4AA+AyQALgGIABwBiAAcAh0ASAKdAEgDaQBIApQASAF1ADABdQAmAasAVAGrADQBOgBLAToAPAC8AAQBXAAEAW8AHgFvAB4A0gAeANIAHgHEACwBxAAyASMAJgCfACYD7QBMAt4AKgJLACUCSgAtAxoAMwH4ADQDBAAbAVcAJwDqAEsA6gBLAhMAKQIUACoCPAAxAhUAQQJEAC0DAwAXAlkALgJaAB8CJgAuAiYATQImAFoCJgBMAiYASwImAGMCJgBkAiYAJQImADoCJv/2Am4AJgJIAEYDEgApAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABMgAYANUAAADVAAABMwAQAX0AEADkAAAAwQAAAAAAAgAAAAMAAAAUAAMAAQAAABQABAMUAAAAKgAgAAQACgAvADkAfgCsAQcBGwEjATMBNwFIAVsBZQF+IBQgGiAeICIgJiCsISL//wAAACAAMAA6AKAArgEKAR4BJgE2ATkBSgFeAWggEyAYIBwgICAmIKwhIv//AAAAuAAAAAAAAAAAAAAAAAAAAAAAAAAAAADg+QAAAAAAAODa4ILgAwABACoAAABGAM4A5gGYAboBxAHeAeAB/gIgAi4AAAJYAlwCYAAAAAAAAAAAAPoBAQEdAQgBLQE9ASABHgEPARABBwExAP0BCwD8AQkA/gD/ATcBNQE2AQMBHwABAAwADQASABYAIAAhACUAJwAyADMANQA7ADwAQgBNAE8AUABUAFgAWwBmAGcAaQBqAG4BEwEKARQBOwEOAVwAcgB9AH4AgwCHAJEAkgCWAJgAowCkAKYArACtALMAvgDAAMEAxQDKAM0A2ADZANsA3ADgAREBJwESATkA+wEC" +
        "ASsBLwEsATABKAEiAVsBIwDmARsBOgEkAV8BJgE4APcA+AFdATwBIQEFAWAA9gDnARwA9ADzAPUBBAAGAAIABAAKAAUACQALABAAHQAXABoAGwAuACkAKwAsABUAQABHAEMARQBLAEYBMwBKAGAAXABeAF8AawBOAMkAdwBzAHUAewB2AHoAfACBAI4AiACLAIwAngCaAJwAnQCGALEAuAC0ALYAvAC3ATQAuwDSAM4A0ADRAN0AvwDfAAcAeAADAHQACAB5AA4AfwARAIIADwCAABMAhAAUAIUAHgCPABgAiQAcAI0AHwCQABkAigAiAJMAJACVACMAlAAmAJcAMQChAC8AnwAqAJsAMACgAC0AmQAoAKIANAClADYApwA4AKkANwCoADkAqgA6AKsAPQCuAD8AsAA+AK8AQQCyAEkAugBEALUASAC5AEwAvQBRAMIAUwDEAFIAwwBVAMYAVwDIAFYAxwBaAMwAWQDLAGUA1wBiANQAXQDPAGQA1gBhANMAYwDVAGgA2gBsAN4AbQBvAOEAcQDjAHAA4gEZARoBFQEXARgBFgEpASoBBgAAAAAAGwAnADMAPwBLAFcAYwBvAHsAhwCrAOIBEAEcASgBNAFAAWMBbwF3AaIBuAHEAdAB3AHoAfQCAAIMAhcCIwI3Am0CeQKFApECqwLMAtgC5ALvAvoDBQMQAxsDJgMxAzwDRwNmA4EDjQOcA6cDswO/A8sD4gP+BBUEIQQtBDkERQRoBJoEpgSyBL4EygTWBOIE7gUoBTQFdwWaBb4F+AYjBi8GOwZHBpAGnAaoBrQGxQbRBt0HAQcNBxkHJQcxBz0HSQdVB2EHbQd5B40Hqwe3B9MH6Qf1CAEIDQgjCC8IOwhHCIwImAikCLAIvAjICNMI3wjrCPYJYQmZCcoJ1gniCe4J+goyCj4KfQrCCvoLBgsSCx4LKgs2C0ILTgtZC2ULggvyC/4MCgwWDDoMZQyBDI0MmAyjDK4MuQzE" +
        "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" +
        "/9sAs//jALT/4wC1/+MAtv/jALf/4wC4/+MAuf/jALr/4wC8/+MAvf/jAMD/4wDs/8cA7f/vAPD/9AD8/7oA/f+tAQD/ugEJ/7EBDv+zARD/4gEf/9EBIP/ZATH/7wAYAAH/zwAC/88AA//PAAT/zwAF/88ABv/PAAf/zwAI/88ACf/PAAr/zwBY/7YAWf+2AFr/tgBm/88AZ//YAGj/2ABp/7oAav+7AGv/uwBs/7sAbf+7APz/xwEA/8cBEP/ZAAQA7P/jAO3/7ADw/+8BMf/vABgAMv+tALv/pgC+/84A2P/EANv/0QDo/9sA6v/tAOv/6gDs/8QA8P/eAPH/7wD9/7AA///NAQL/0QEDABQBBP+fAQn/wwEKAAQBDv/EARH/4gEf/58BIP/OATH/xQEz/8QAAgEJ/+IBDv/YABUAMv/EANj/7wDo/9kA6v/mAOv/7wDs/6oA7f/mAO7/3gDvABQA8P/dAPH/5AD9/7kA/v/iAQL/4QEJ/7EBCgAGAQ7/nQEf/6UBIP/EATH/xwEz/7sAFgAy/9gASv/sALv/zQDY/+8A6P/YAOr/5gDr/+oA7P/OAO3/3gDu/9gA8P/YAPH/4wD9/8QA///hAQL/4gEJ/8QBDv+6ARH/4gEf/7ABIP/OATH/xwEz/9UAYAAN/9EADv/RAA//0QAQ/9EAEf/RACH/0QAi/9EAJP/RAEL/0QBD/9EARP/RAEX/0QBG/9EAR//RAEj/0QBJ/9EAS//RAEz/0QBP/9EAcv/rAHP/6wB0/+sAdf/rAHb/6wB3/+sAeP/rAHn/6wB6/+sAe//rAHz/6wB+/+EAf//hAID/4QCB/+EAgv/hAIP/4QCE/+EAhf/hAIb/4QCH/+EAiP/hAIn/4QCK/+EAi//hAIz/4QCN/+EAjv/hAI//4QCQ/+EAkgAAAJMAAACUAAAAlQAAALP/4QC0/+EAtf/hALb/4QC3/+EAuP/hALn/4QC6/+EAvP/hAL3/4QDA" +
        "/+EAxf/vAMb/7wDH/+8AyP/vAM3/6QDO/+kAz//pAND/6QDR/+kA0v/pANP/6QDU/+kA1f/pANb/6QDX/+kA2P/iANn/4gDa/+IA3P/rAN3/6wDe/+sA3//rAOj/1wDr/+wA7P/OAO3/1wDu/9kA8P/YAPH/2AED/+sBH//mATP/2QAXADL/rwBK/88A2P/WAOj/2ADq/+YA6//RAOz/tgDt/9EA7v/PAPD/zwDx/9kA/f/AAP7/4QD//9wBAv/hAQT/pwEJ/8MBDv+6ARH/zgEf/5IBIP+6ATH/uQEz/8QABQB9AAAA2P/tAO//5gEH/98BCv/XAAYA2P/wAO//7wED/+IBB//pAQr/1QEQ//wANQBy/+wAc//sAHT/7AB1/+wAdv/sAHf/7AB4/+wAef/sAHr/7AB7/+wAfP/sAH7/7AB//+wAgP/sAIH/7ACC/+wAg//sAIT/7ACF/+wAhv/sAIf/7ACI/+wAif/sAIr/7ACL/+wAjP/sAI3/7ACO/+wAj//sAJD/7ACS/9gAk//YAJT/2ACV/9gAs//sALT/7AC1/+wAtv/sALf/7AC4/+wAuf/sALr/7AC8/+wAvf/sAMD/7ADF/+0Axv/tAMf/7QDI/+0A7P/sAPz/4gEA/+IBH//bAAMAowAUANgAAwEKAAAAHgB+AAAAfwAAAIAAAACBAAAAggAAAIMAAACEAAAAhQAAAIYAAACHAAAAiAAAAIkAAACKAAAAiwAAAIwAAACNAAAAjgAAAI8AAACQAAAAswAAALQAAAC1AAAAtgAAALcAAAC4AAAAuQAAALoAAAC8AAAAvQAAAMAAAAACAJgAAADF/+MAAQDF/+MAAwDY//YBB//pAQr/2AABANj/6gAGANj/7ADb/+kA7//ZAQP/7AEH/+kBCv/NAAsA2P/nANv/6wDp/9gA7/+7APH/7wED/+IBB//eAQn/9QEK/7EBEP/XARL/zgACAKMAGgEK/9kABgC7/+0AxQAA" +
        "AOoABwDrAAMA/f/hAP4AEQAMANj/5QDc/+sA3f/rAN7/6wDf/+sA6f/vAO//0QDx/+wBA//jAQf/2wEK/84BEP/9AAgA2P/lAOn/7wDv/9EA8f/sAQP/4wEH/9sBCv/OARD//QAlAH7/9AB///QAgP/0AIH/9ACC//QAg//0AIT/9ACF//QAhv/0AIf/9ACI//QAif/0AIr/9ACL//QAjP/0AI3/9ACO//QAj//0AJD/9ACz//QAtP/0ALX/9AC2//QAt//0ALj/9AC5//QAuv/0ALz/9AC9//QAwP/0ANj/zwDc/9IA3f/SAN7/0gDf/9IA7//ZAQf/xAACAOoAHgD9ADQAPgBy/+cAc//nAHT/5wB1/+cAdv/nAHf/5wB4/+cAef/nAHr/5wB7/+cAfP/nAH7/5wB//+cAgP/nAIH/5wCC/+cAg//nAIT/5wCF/+cAhv/nAIf/5wCI/+cAif/nAIr/5wCL/+cAjP/nAI3/5wCO/+cAj//nAJD/5wCRABQAkv/rAJP/6wCU/+sAlf/rALP/5wC0/+cAtf/nALb/5wC3/+cAuP/nALn/5wC6/+cAu//qALz/5wC9/+cAwP/nAMX/5gDG/+YAx//mAMj/5gDKAAMAywADAMwAAwDqAAMA7P/sAPz/2AD9/84BAP/YAQT/0QEf/88BIP/tAAUA7P/vAPD/7wD9/+IBBP/mAR//2AApAHL//QBz//0AdP/9AHX//QB2//0Ad//9AHj//QB5//0Aev/9AHv//QB8//0Afv/rAH//6wCA/+sAgf/rAIL/6wCD/+sAhP/rAIX/6wCG/+sAh//rAIj/6wCJ/+sAiv/rAIv/6wCM/+sAjf/rAI7/6wCP/+sAkP/rALP/6wC0/+sAtf/rALb/6wC3/+sAuP/rALn/6wC6/+sAvP/rAL3/6wDA/+sACQC7/9cA7P/iAO8ABAD9/8MBBP/FAQn/2AEf/8UBIP/9ATP/7wABAOz/5gAfAAH/2AAC" +
        "/9gAA//YAAT/2AAF/9gABv/YAAf/2AAI/9gACf/YAAr/2AAL/9IAWP/bAFn/2wBa/9sAZv/ZAGf/2ABo/9gAaf/XAGr/2ABr/9gAbP/YAG3/2ADq//YA7//yAPz/2AD9/+IBAP/YAQn/2AEK/9kBDv/EARD/2QBHAA3/9gAO//YAD//2ABD/9gAR//YAIf/2ACL/9gAk//YAQv/2AEP/9gBE//YARf/2AEb/9gBH//YASP/2AEn/9gBL//YATP/2AE//9gBY/+oAWf/qAFr/6gBm/94AZ//mAGj/5gBq/9UAa//VAGz/1QBt/9UAfv/vAH//7wCA/+8Agf/vAIL/7wCD/+8AhP/vAIX/7wCG/+8Ah//vAIj/7wCJ/+8Aiv/vAIv/7wCM/+8Ajf/vAI7/7wCP/+8AkP/vAJEAAwCz/+8AtP/vALX/7wC2/+8At//vALj/7wC5/+8Auv/vALz/7wC9/+8AwP/vANgAAwDbAAMA6P/2AOz/7wDv/+8A8P/vAPH/9gEIAAQBMf/mATP/7wE0/+YAHgAB/9gAAv/YAAP/2AAE/9gABf/YAAb/2AAH/9gACP/YAAn/2AAK/9gAC//jAFj/3gBZ/94AWv/eAGb/2wBn/+IAaP/iAGn/2ABq/88Aa//PAGz/zwBt/88A6f/vAO//7wDx/+MBB//sAQn/0QEK/9kBH//jAT3/7wARAFj/2ABZ/9gAWv/YAGb/2wBn/+sAaP/rAGr/4gBr/+IAbP/iAG3/4gDc/+sA3f/rAN7/6wDf/+sBB//VASAAJwE9//wALAAB/9UAAv/VAAP/1QAE/9UABf/VAAb/1QAH/9UACP/VAAn/1QAK/9UAC//eAFj/7wBZ/+8AWv/vAGb/3gBn/94AaP/eAGn/2ABq/9IAa//SAGz/0gBt/9IAkv/9AJP//QCU//0Alf/9ANn/7wDa/+8A3P/vAN3/7wDe/+8A3//vAOr/7wDv/+8A8f/jAQf/4QEIAAQBCf/i" +
        "AQ7/zwEY/+sBGv/rAR3/7wEe/+8BH//mACcAAf/ZAAL/2QAD/9kABP/ZAAX/2QAG/9kAB//ZAAj/2QAJ/9kACv/ZAAv/0QBY/94AWf/eAFr/3gBm/94AZ//YAGj/2ABp/9AAav/FAGv/xQBs/8UAbf/FAJL/7wCT/+8AlP/vAJX/7wDq/+YA7f/sAO//5gDx/+wA/P/ZAQD/2QEH/+EBCf/ZAQr/5QEO/9gBEP/iAR//5gE9/+8AfwAB/6kAAv+pAAP/qQAE/6kABf+pAAb/qQAH/6kACP+pAAn/qQAK/6kADf/mAA7/5gAP/+YAEP/mABH/5gAh/+YAIv/mACT/5gAy/9gAQv/mAEP/5gBE/+YARf/mAEb/5gBH/+YASP/mAEn/5gBK/+UAS//mAEz/5gBP/+YAZgAUAGcAAwBoAAMAcv/eAHP/3gB0/94Adf/eAHb/3gB3/94AeP/eAHn/3gB6/94Ae//eAHz/3gB+/8UAf//FAID/xQCB/8UAgv/FAIP/xQCE/8UAhf/FAIb/xQCH/8UAiP/FAIn/xQCK/8UAi//FAIz/xQCN/8UAjv/FAI//xQCQ/8UAkQADAJL/1ACT/9QAlP/UAJX/1ACZ/+YArP/mAK3/5gCu/+YAr//mALD/5gCx/+YAs//FALT/xQC1/8UAtv/FALf/xQC4/8UAuf/FALr/xQC8/8UAvf/FAL7/3gDA/8UAwf/mAML/5gDD/+YAxP/mAMX/wQDG/8EAx//BAMj/wQDo//IA6QAEAOr/5gDr/+YA7P/FAO3/4wDu/+YA8P/vAPH/5gD8/8QA/f/OAP//2wEA/8QBBP++AQn/qQEL/94BDP/eAQ3/3gEO/8cBFf/EARb/xAEb/88BHQAeAR4AHgEf/5kBIP/RASv/2QEx/+YBM//mATT/3gE3/9sAJAAB/+IAAv/iAAP/4gAE/+IABf/iAAb/4gAH/+IACP/iAAn/4gAK/+IAC//jAFj/3gBZ/94AWv/e" +
        "AGb/3QBn/9gAaP/YAGn/2ABq/88Aa//PAGz/zwBt/88A2f/vANr/7wDp/+wA6v/vAO//5gDx/+MBB//iAQn/3gEK/9kBDv/VARD/1wEY/+wBGv/sAR//5gAiAAH/0AAC/9AAA//QAAT/0AAF/9AABv/QAAf/0AAI/9AACf/QAAr/0AAL/88AOgAXAFj/3gBZ/94AWv/eAGb/4gBn/9kAaP/ZAGn/zQBq/84Aa//OAGz/zgBt/84A6f/vAOr/7wDr/+8A7//mAPD/7wD8/+IBAP/iAQn/zgEK/+IBDv/OARD/3wApAA3/7AAO/+wAD//sABD/7AAR/+wAIf/sACL/7AAk/+wAQv/sAEP/7ABE/+wARf/sAEb/7ABH/+wASP/sAEn/7ABL/+wATP/sAE//7ABY/7AAWf+wAFr/sABm/7kAZ//NAGj/zQBq/7YAa/+2AGz/tgBt/7YAyv/iAMv/4gDM/+IA2P/PANn/4gDa/+IA3P/NAN3/zQDe/80A3//NAQr/ywE9/9QABQBm/+IAav/hAGv/4QBs/+EAbf/hAAcAWP/PAFn/zwBa/88Aav/9AGv//QBs//0Abf/9AAoA2P/YAOj/2ADp/+kA7v/iAO//4gDx/+IBA//ZAQr/xAER/84BN//EAAEBB//6AAoAWP/RAFn/0QBa/9EAZv/hAGf/4gBo/+IAav/hAGv/4QBs/+EAbf/hABgAAf+6AAL/ugAD/7oABP+6AAX/ugAG/7oAB/+6AAj/ugAJ/7oACv+6AAv/nQAy/88Aaf/sAPz/pQD9/7oBAP+lAQT/kgEJ/7kBDv+mARD/ygEV/9gBFv/YARwAAAEf/8cAMgBY/8UAWf/FAFr/xQBq/8UAa//FAGz/xQBt/8UAfv/sAH//7ACA/+wAgf/sAIL/7ACD/+wAhP/sAIX/7ACG/+wAh//sAIj/7ACJ/+wAiv/sAIv/7ACM/+wAjf/sAI7/7ACP/+wAkP/sALP/7AC0/+wAtf/s" +
        "ALb/7AC3/+wAuP/sALn/7AC6/+wAvP/sAL3/7ADA/+wA2P/mAOAAFADhABQA4gAUAOMAFADu/9kA7//mAPH/5gED/9kBCv/hARUAJwEWACcBPf/oAEMAAf+lAAL/pQAD/6UABP+lAAX/pQAG/6UAB/+lAAj/pQAJ/6UACv+lAAv/jwAy/7sAcv/yAHP/8gB0//IAdf/yAHb/8gB3//IAeP/yAHn/8gB6//IAe//yAHz/8gB+/+kAf//pAID/6QCB/+kAgv/pAIP/6QCE/+kAhf/pAIb/6QCH/+kAiP/pAIn/6QCK/+kAi//pAIz/6QCN/+kAjv/pAI//6QCQ/+kAs//pALT/6QC1/+kAtv/pALf/6QC4/+kAuf/pALr/6QC8/+kAvf/pAMD/6QDF/+MAxv/jAMf/4wDI/+MA7P+cAO3/3wDu/+EA8P/iAQH/+gEE/6YBCf+YAQ7/oAEf/80BIP/XAJwADAA5AA3/4gAO/+IAD//iABD/4gAR/+IAEgA5ABMAOQAWADkAFwA5ABgAOQAZADkAGgA5ABsAOQAcADkAHQA5AB4AOQAfADkAIAA5ACH/4gAi/+IAJP/iACUAOQAnADkAKQA5ACoAOQArADwALAArAC0AOQAuADkALwA/ADEAOQAy/9gAMwA5ADQAOQA1ADkANgA5ADcAOQA4ADkAOQA5ADsAOQA8ADkAPQA5AD4AOQBAADkAQv/iAEP/4gBE/+IARf/iAEb/4gBH/+IASP/iAEn/4gBK/+IAS//iAEz/4gBNADkATgA5AE//4gBQADkAUQA5AFIAOQBYABQAWQAUAFoAFABmAB4AZwADAGgAAwBqABUAawAVAGwAFQBtABUAcv/NAHP/zQB0/80Adf/NAHb/zQB3/80AeP/NAHn/zQB6/80Ae//NAHz/zQB+/9EAf//RAID/0QCB/9EAgv/RAIP/0QCE/9EAhf/RAIb/0QCH/9EAiP/RAIn/0QCK/9EAi//RAIz/0QCN" +
        "/9EAjv/RAI//0QCQ/9EAkv/fAJP/3wCU/98Alf/fAJn/7gCs/+4Arf/uAK7/7gCv/+4AsP/uALH/7gCz/9EAtP/RALX/0QC2/9EAt//RALj/0QC5/9EAuv/RALz/0QC9/9EAwP/RAMH/7gDC/+4Aw//uAMT/7gDF/+IAxv/iAMf/4gDI/+IA6P/sAOv/2QDs/7sA7f/iAO7/4wDw/94A8f/ZAPz/igD9/8QBAP+KAQT/wwEH//oBCf+IAQv/wAEM/8ABDf/AAQ7/awEV/6cBFv+nAR//oAEg/84BJwA5ASgAOQEx/8cATwAN/+8ADv/vAA//7wAQ/+8AEf/vACH/7wAi/+8AJP/vAEL/7wBD/+8ARP/vAEX/7wBG/+8AR//vAEj/7wBJ/+8AS//vAEz/7wBP/+8AWP/5AFn/+QBa//kAZv/EAGf/xwBo/8cAav+6AGv/ugBs/7oAbf+6AH7/8gB///IAgP/yAIH/8gCC//IAg//yAIT/8gCF//IAhv/yAIf/8gCI//IAif/yAIr/8gCL//IAjP/yAI3/8gCO//IAj//yAJD/8gCz//IAtP/yALX/8gC2//IAt//yALj/8gC5//IAuv/yALz/8gC9//IAwP/yAOj/4wDu/+EA7//mAPD/2QDx/+IA/QA5AQP/4gEK/3cBC//iAQz/4gEN/+IBDgApARUALwEWAC8BF/+zARj/ugEZ/7MBGv+6AR3/pQEe/6UAAwDv/8UBCf/PAQr/zwA1AA3/1QAO/9UAD//VABD/1QAR/9UAIf/VACL/1QAk/9UAQv/VAEP/1QBE/9UARf/VAEb/1QBH/9UASP/VAEn/1QBL/9UATP/VAE//1QBY/8QAWf/EAFr/xABb/9gAXP/YAF3/2ABe/9gAX//YAGD/2ABh/9gAYv/YAGP/2ABk/9gAZf/YAGb/nQBn/7oAaP+6AGr/ugBr/7oAbP+6AG3/ugCjAAgA6P/EAOn/zQDs/80A7f/VAO7/sQDv" +
        "/94A8P/VAPH/ugED/88BB/+gAQr/WgEg/9gAVAAB/94AAv/eAAP/3gAE/94ABf/eAAb/3gAH/94ACP/eAAn/3gAK/94ADf+9AA7/vQAP/70AEP+9ABH/vQAh/70AIv+9ACT/vQBC/70AQ/+9AET/vQBF/70ARv+9AEf/vQBI/70ASf+9AEv/vQBM/70AT/+9AHL/1wBz/9cAdP/XAHX/1wB2/9cAd//XAHj/1wB5/9cAev/XAHv/1wB8/9cAfv/XAH//1wCA/9cAgf/XAIL/1wCD/9cAhP/XAIX/1wCG/9cAh//XAIj/1wCJ/9cAiv/XAIv/1wCM/9cAjf/XAI7/1wCP/9cAkP/XALP/1wC0/9cAtf/XALb/1wC3/9cAuP/XALn/1wC6/9cAvP/XAL3/1wDA/9cAxf/sAMb/7ADH/+wAyP/sAMr/7wDL/+8AzP/vAOj/2QDs/9kA7v/iAPD/1wDx/+EBH//ZASD/2AAxAA3/4QAO/+EAD//hABD/4QAR/+EAIf/hACL/4QAk/+EAQv/hAEP/4QBE/+EARf/hAEb/4QBH/+EASP/hAEn/4QBL/+EATP/hAE//4QB+/84Af//OAID/zgCB/84Agv/OAIP/zgCE/84Ahf/OAIb/zgCH/84AiP/OAIn/zgCK/84Ai//OAIz/zgCN/84Ajv/OAI//zgCQ/84As//OALT/zgC1/84Atv/OALf/zgC4/84Auf/OALr/zgC8/84Avf/OAMD/zgAXAAH/xwAC/8cAA//HAAT/xwAF/8cABv/HAAf/xwAI/8cACf/HAAr/xwAL/70AWP/iAFn/4gBa/+IAZ//iAGj/4gBq/84Aa//OAGz/zgBt/84A/P/OAP3/4QEA/84AAgED//0BCv+vAAcAMv+wAOz/ugDt/+EA8P/vAQT/rwEJ/5wBH/+nAAcAMv++AOz/3ADt/9cA8P/YAQn/iQEf/5wBIP/NAAEA7//ZAAUAMv+6AOz/ywDt/+IA7wAe" +
        "AR//sAAwAAH/0wAC/9MAA//TAAT/0wAF/9MABv/TAAf/0wAI/9MACf/TAAr/0wAL/8QAWP/HAFn/xwBa/8cAZv/EAGf/1wBo/9cAaf/HAGr/pwBr/6cAbP+nAG3/pwDZ/+8A2v/vANz/7ADd/+wA3v/sAN//7ADp//8A6v/bAOv/7ADs/+8A7//AAPD/5gD8/+IA/f/fAQD/4gED/+IBB//fAQn/zgEK/84BDv/EARD/uwEd/88BHv/PATb/zwE3/+IBPf/YAC8ADf/9AA7//QAP//0AEP/9ABH//QAh//0AIv/9ACT//QBC//0AQ//9AET//QBF//0ARv/9AEf//QBI//0ASf/9AEv//QBM//0AT//9AFj/1QBZ/9UAWv/VAGb/zQBn/+EAaP/hAGr/wwBr/8MAbP/DAG3/wwDY//0A2f/9ANr//QDc//0A3f/9AN7//QDf//0A7P/8AO//5gDx/+wBA//YAQf/2gEK/9UBGP/4ARr/+AEd/9IBHv/SAT3/6QACAGn/7AEQ/+IAAQDvABUAFgAB/9sAAv/bAAP/2wAE/9sABf/bAAb/2wAH/9sACP/bAAn/2wAK/9sAWP/FAFn/xQBa/8UAZv/HAGf/xwBo/8cAav+5AGv/uQBs/7kAbf+5AO//zAEJ/9EAGwAB/+sAAv/rAAP/6wAE/+sABf/rAAb/6wAH/+sACP/rAAn/6wAK/+sAC//MAFj/xABZ/8QAWv/EAGb/uwBn/9UAaP/VAGn/2QBq/8QAa//EAGz/xABt/8QA3P/vAN3/7wDe/+8A3//vAO//3gACAOn/5gDv/94ABQDv/9gA/P/EAQD/xAEQ/8UBH/+9AAIBEP/YAR//2AACCAgABAAACNIJ/AAiAB4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAA" +
        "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";
    public const string SemiBold =
        "AAEAAAAOAIAAAwBgR0RFRhGaDroAAFbIAAAAukdQT1MG0r45AABXhAAALmBHU1VCIrQm/gAAheQAAABeT1MvMmHi9YoAAAFoAAAAYGNtYXBJpeq4AAAHUAAAAyhnYXNwAAAAEAAAVsAAAAAIZ2x5ZiK7j9AAAA1AAABFNGhlYWQqyN+SAAAA7AAAADZoaGVhB8EDCwAAASQAAAAkaG10eM0vN9kAAAHIAAAFiGxvY2Gv7p7BAAAKeAAAAsZtYXhwAXEAtwAAAUgAAAAgbmFtZWKziX8AAFJ0AAAELHBvc3T/nwAyAABWoAAAACAAAQAAAAQBBi6nIVhfDzz1AAMD6AAAAADgeSBwAAAAAOdXenf/xv70BBgDzgAAAAYAAgAAAAAAAAABAAAD4P7KAAAET//G/o8EGAABAAAAAAAAAAAAAAAAAAABYgABAAABYgBVAAYAYAAFAAEAAAAAAAAAAAAAAAAAAwABAAQCQAJYAAUAAAKKAlgAAABLAooCWAAAAV4AMgEvAAAAAAAAAAAAAAAAgAAABwAAAAoAAAAAAAAAAEdPT0cAwAAgISID4P7KAAAD9AE2AAAAkwAAAAAB+AK8AAAAIAAYAh4ARwK4ABkCuAAZArgAGQK4ABkCuAAZArgAGQK4ABkCuAAZArgAGQK4ABkDpwAZAnQARwLcAC4C3AAuAtwALgLcAC4C3AAuAr0ARwK9AEcCzAAGAswABgJCAEcCQgBHAkIARwJCAEcCQgBHAkIARwJCAEcCQgBHAkIARwJCAEcCJgBHAwQALgMEAC4DBAAuAwQALgLAAEcC/gAgAQUARwLxAEcBBQAQAQX/6gEF//IBBf/vAQUARwEFABABBf/KAQX/7AEF/90CEQAdAnkARwJ5AEcCJQBHAiUAFgIlAEcCJQBHAiUARwI+ABYDaQBHAs4ARwLOAEcCzgBHAs4ARwLOAEcCzgBHAw0ALgMNAC4DDQAuAw0ALgMNAC4DDQAuAw0ALgMN" +
        "AC4DCQAcAw0ALgRPAC4CXABHAlwARwMNAC4CbABHAmwARwJsAEcCbABHAlUALQJVAC0CVQAtAlUALQJLABwCSwAcAksAHAKkAEACpABAAqQAQAKkAEACpABAAqQAQAKkAEACpABAAqQAQAKkAEACpABAArcAEQPrABoD6wAaAooAIQJqABACagAQAmoAEAJqABACNwAwAjcAMAI3ADACNwAwAj4AMwI+ADMCPgAzAj4AMwI+ADMCPgAzAj4AMwI+ADMCPgAzAj4AMwOnADMChgBDAlQAMgJUADICVAAyAlQAMgJUADIChgAyAukAMgKqADICegAyAlAAMgJQADICUAAyAlAAMgJQADICUAAyAlAAMgJQADICUAAyAlAAMgFqABQCSQAqAkkAKgJJACoCSQAqAl0AQwKAAB0BCAA4AP4AQwD+AA0A/v/nAP7/7wD+/+wA/gANAP7/xgD+/+kA/v/UAe8AOAEJ/+MCLABDAiwAQwD+AEMA/gANAWAAQwD+AEMBrABDARoACgOeAEMCXABDAlwAQwJcAEMCXABDAlwAQwJWAEMCXQAyAl0AMgJdADICXQAyAl0AMgJdADICXQAyAl0AMgJTACACXQAyA9EAMgKGAEMChgBDAoYAMgGNAEMBjQBDAY0AQwGNAEMCCwAoAgsAKAILACgCCwAoArgARAGlACABpQAgAaUAIAJcADwCXAA8AlwAPAJcADwCXAA8AlwAPAJcADwCXAA8AlwAPAJcADwCXAA8AioAEwMjABMDIwATAiUAFAJOABQCTgAUAk4AFAJOABQB4QAiAeEAIgHhACIB4QAiAlQAFAJoABQB8gAzAd4AMgK6AC4BXAAfAkEANgJXADECfgArAmoAQQJ5ADMCGAAcAnEAPQJ5ADwB6f/2A0QAGQMfABkDewAVAOQAGQFgACEBXAAVAVUAGQD0AAAA9AAAAOwAKwDjABEA7wArAQcAHQKMACsBIwBGASMARgIWACECFgAq" +
        "AOwAKwF7ADkB9wBEA0kAJAGhABgBoQAYAjUASwKwAEwDiQBMAsIATAGLAC4BiwAhAcoAVgHKADwBZgBHAWYAOADrABEBpwARAawAHgGsAB4A8gAeAPIAHgHvACoB7wAyAVgAJwC6ACcECgBMAv8AKQJ5ACECYAAtAxQALgH8AC8DMgAbAWUAJgEFAEcBBQBHAkYALQJGAC0CVAAyAigAPwJVAC0DEAAWAmwAKgJ8ABkCOwAtAjsATgI7AFgCOwBKAjsASwI7AGACOwBgAjsAKAI7ACYCO//3ApUAJAJlAEMDZAAqAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABSQARAOQAAADkAAABOgANAYsADQD/AAAA1wAAAAAAAgAAAAMAAAAUAAMAAQAAABQABAMUAAAAKgAgAAQACgAvADkAfgCsAQcBGwEjATMBNwFIAVsBZQF+IBQgGiAeICIgJiCsISL//wAAACAAMAA6AKAArgEKAR4BJgE2ATkBSgFeAWggEyAYIBwgICAmIKwhIv//AAAAuAAAAAAAAAAAAAAAAAAAAAAAAAAAAADg+QAAAAAAAODa4ILgAwABACoAAABGAM4A5gGYAboBxAHeAeAB/gIgAi4AAAJYAlwCYAAAAAAAAAAAAPoBAQEdAQgBLQE9ASABHgEPARABBwExAP0BCwD8AQkA/gD/ATcBNQE2AQMBHwABAAwADQASABYAIAAhACUAJwAyADMANQA7ADwAQgBNAE8AUABUAFgAWwBmAGcAaQBqAG4BEwEKARQBOwEOAVwAcgB9AH4AgwCHAJEAkgCWAJgAowCkAKYArACtALMAvgDAAMEAxQDKAM0A2ADZANsA3ADgAREBJwESATkA+wEC" +
        "ASsBLwEsATABKAEiAVsBIwDmARsBOgEkAV8BJgE4APcA+AFdATwBIQEFAWAA9gDnARwA9ADzAPUBBAAGAAIABAAKAAUACQALABAAHQAXABoAGwAuACkAKwAsABUAQABHAEMARQBLAEYBMwBKAGAAXABeAF8AawBOAMkAdwBzAHUAewB2AHoAfACBAI4AiACLAIwAngCaAJwAnQCGALEAuAC0ALYAvAC3ATQAuwDSAM4A0ADRAN0AvwDfAAcAeAADAHQACAB5AA4AfwARAIIADwCAABMAhAAUAIUAHgCPABgAiQAcAI0AHwCQABkAigAiAJMAJACVACMAlAAmAJcAMQChAC8AnwAqAJsAMACgAC0AmQAoAKIANAClADYApwA4AKkANwCoADkAqgA6AKsAPQCuAD8AsAA+AK8AQQCyAEkAugBEALUASAC5AEwAvQBRAMIAUwDEAFIAwwBVAMYAVwDIAFYAxwBaAMwAWQDLAGUA1wBiANQAXQDPAGQA1gBhANMAYwDVAGgA2gBsAN4AbQBvAOEAcQDjAHAA4gEZARoBFQEXARgBFgEpASoBBgAAAAAAGwAnADMAPwBLAFcAYwBvAHsAhwCqAOIBEAEcASgBNAFAAWMBbwF3AaIBuAHEAdAB3AHoAfQCAAIMAhcCIwI3Am0CeQKFApECqwLMAtgC5ALvAvoDBQMQAxsDJgMxAzwDRwNmA4ADjAObA6YDsgO+A8oD4QP9BBQEIAQsBDgERARnBJkEpQSxBL0EyQTVBOEE7QUmBTIFdQWYBbwF9gYhBi0GOQZFBo8GmwanBrMGxAbQBtwHAAcMBxgHJAcwBzwHSAdUB2AHbAd4B4wHqge2B9AH5QfxB/0ICQgfCCsINwhDCIgIlAigCKwIuAjECM8I2wjnCPIJXQmVCcYJ0gneCeoJ9gouCjoKeQq+CvYLAgsOCxoLJgsyCz4LSgtVC2ELfgvuC/kMBQwRDDUMYQx9DIkMlAyfDKoMtQzA" +
        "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" +
        "AAwA2P/oANz/5wDd/+cA3v/nAN//5wDp//YA7//YAPH/7AED/+cBB//aAQr/zgEQ//YACADY/+gA6f/2AO//2ADx/+wBA//nAQf/2gEK/84BEP/2ACUAfv/5AH//+QCA//kAgf/5AIL/+QCD//kAhP/5AIX/+QCG//kAh//5AIj/+QCJ//kAiv/5AIv/+QCM//kAjf/5AI7/+QCP//kAkP/5ALP/+QC0//kAtf/5ALb/+QC3//kAuP/5ALn/+QC6//kAvP/5AL3/+QDA//kA2P/TANz/3QDd/90A3v/dAN//3QDv/90BB//EAAIA6gAeAP0AHgA+AHL/4wBz/+MAdP/jAHX/4wB2/+MAd//jAHj/4wB5/+MAev/jAHv/4wB8/+MAfv/oAH//6ACA/+gAgf/oAIL/6ACD/+gAhP/oAIX/6ACG/+gAh//oAIj/6ACJ/+gAiv/oAIv/6ACM/+gAjf/oAI7/6ACP/+gAkP/oAJEAFACS/+cAk//nAJT/5wCV/+cAs//oALT/6AC1/+gAtv/oALf/6AC4/+gAuf/oALr/6AC7//MAvP/oAL3/6ADA/+gAxf/sAMb/7ADH/+wAyP/sAMoACgDLAAoAzAAKAOoACgDs/+wA/P/YAP3/zgEA/9gBBP/YAR//0wEg/+8ABQDs//YA8P/2AP3/4gEE//EBH//YACkAcv/2AHP/9gB0//YAdf/2AHb/9gB3//YAeP/2AHn/9gB6//YAe//2AHz/9gB+/+cAf//nAID/5wCB/+cAgv/nAIP/5wCE/+cAhf/nAIb/5wCH/+cAiP/nAIn/5wCK/+cAi//nAIz/5wCN/+cAjv/nAI//5wCQ/+cAs//nALT/5wC1/+cAtv/nALf/5wC4/+cAuf/nALr/5wC8/+cAvf/nAMD/5wAJALv/6ADs/+IA7wAPAP3/vwEE/8kBCf/YAR//yQEg//YBM//2AAEA7P/xAB8AAf/YAAL/2AAD/9gABP/YAAX/2AAG" +
        "/9gAB//YAAj/2AAJ/9gACv/YAAv/3QBY/+IAWf/iAFr/4gBm/90AZ//YAGj/2ABp/9MAav/YAGv/2ABs/9gAbf/YAOr/+gDv//gA/P/YAP3/4gEA/9gBCf/YAQr/3QEO/8QBEP/dAEcADf/6AA7/+gAP//oAEP/6ABH/+gAh//oAIv/6ACT/+gBC//oAQ//6AET/+gBF//oARv/6AEf/+gBI//oASf/6AEv/+gBM//oAT//6AFj/8wBZ//MAWv/zAGb/7ABn//EAaP/xAGr/5wBr/+cAbP/nAG3/5wB+//YAf//2AID/9gCB//YAgv/2AIP/9gCE//YAhf/2AIb/9gCH//YAiP/2AIn/9gCK//YAi//2AIz/9gCN//YAjv/2AI//9gCQ//YAkQAKALP/9gC0//YAtf/2ALb/9gC3//YAuP/2ALn/9gC6//YAvP/2AL3/9gDA//YA2AAKANsACgDo//oA7P/2AO//9gDw//YA8f/6AQgADwEx//EBM//2ATT/8QAeAAH/3AAC/9wAA//cAAT/3AAF/9wABv/cAAf/3AAI/9wACf/cAAr/3AAL/+cAWP/sAFn/7ABa/+wAZv/iAGf/3gBo/94Aaf/YAGr/0wBr/9MAbP/TAG3/0wDp//YA7//2APH/5wEH/+wBCf/YAQr/3QEf/+cBPf/2ABEAWP/YAFn/2ABa/9gAZv/iAGf/5wBo/+cAav/iAGv/4gBs/+IAbf/iANz/5wDd/+cA3v/nAN//5wEH/84BIAAjAT3/8QAsAAH/1wAC/9cAA//XAAT/1wAF/9cABv/XAAf/1wAI/9cACf/XAAr/1wAL/+wAWP/2AFn/9gBa//YAZv/sAGf/7ABo/+wAaf/YAGr/3QBr/90AbP/dAG3/3QCS//YAk//2AJT/9gCV//YA2f/2ANr/9gDc//YA3f/2AN7/9gDf//YA6v/2AO//9gDx/+cBB//dAQgADwEJ/+IBDv/TARj/5wEa/+cBHf/2" +
        "AR7/9gEf//EAJwAB/90AAv/dAAP/3QAE/90ABf/dAAb/3QAH/90ACP/dAAn/3QAK/90AC//YAFj/7ABZ/+wAWv/sAGb/7ABn/9gAaP/YAGn/1ABq/8kAa//JAGz/yQBt/8kAkv/2AJP/9gCU//YAlf/2AOr/8QDt/+wA7//xAPH/7AD8/90BAP/dAQf/3QEJ/90BCv/sAQ7/2AEQ/+IBH//xAT3/9gB/AAH/sAAC/7AAA/+wAAT/sAAF/7AABv+wAAf/sAAI/7AACf+wAAr/sAAN//EADv/xAA//8QAQ//EAEf/xACH/8QAi//EAJP/xADL/2ABC//EAQ//xAET/8QBF//EARv/xAEf/8QBI//EASf/xAEr/7ABL//EATP/xAE//8QBmABQAZwAKAGgACgBy/+wAc//sAHT/7AB1/+wAdv/sAHf/7AB4/+wAef/sAHr/7AB7/+wAfP/sAH7/zQB//80AgP/NAIH/zQCC/80Ag//NAIT/zQCF/80Ahv/NAIf/zQCI/80Aif/NAIr/zQCL/80AjP/NAI3/zQCO/80Aj//NAJD/zQCRAAoAkv/JAJP/yQCU/8kAlf/JAJn/8QCs//EArf/xAK7/8QCv//EAsP/xALH/8QCz/80AtP/NALX/zQC2/80At//NALj/zQC5/80Auv/NALz/zQC9/80Avv/sAMD/zQDB//EAwv/xAMP/8QDE//EAxf/TAMb/0wDH/9MAyP/TAOj/+ADpAA8A6v/xAOv/8QDs/8kA7f/nAO7/8QDw//YA8f/xAPz/xAD9/84A///iAQD/xAEE/8kBCf+wAQv/7AEM/+wBDf/sAQ7/zgEV/8QBFv/EARv/0wEdAB4BHgAeAR//qwEg/9gBK//dATH/8QEz//EBNP/sATf/4gAkAAH/5gAC/+YAA//mAAT/5gAF/+YABv/mAAf/5gAI/+YACf/mAAr/5gAL/+cAWP/sAFn/7ABa/+wAZv/fAGf/2ABo/9gAaf/Y" +
        "AGr/0wBr/9MAbP/TAG3/0wDZ//YA2v/2AOn/7ADq//YA7//xAPH/5wEH/+IBCf/sAQr/3QEO/84BEP/TARj/7AEa/+wBH//xACIAAf/RAAL/0QAD/9EABP/RAAX/0QAG/9EAB//RAAj/0QAJ/9EACv/RAAv/0wA6AB4AWP/sAFn/7ABa/+wAZv/iAGf/2wBo/9sAaf/JAGr/zgBr/84AbP/OAG3/zgDp//YA6v/2AOv/9gDv//EA8P/2APz/4gEA/+IBCf/OAQr/4gEO/84BEP/YACkADf/sAA7/7AAP/+wAEP/sABH/7AAh/+wAIv/sACT/7ABC/+wAQ//sAET/7ABF/+wARv/sAEf/7ABI/+wASf/sAEv/7ABM/+wAT//sAFj/sABZ/7AAWv+wAGb/tQBn/8kAaP/JAGr/qwBr/6sAbP+rAG3/qwDK/+IAy//iAMz/4gDY/9MA2f/iANr/4gDc/8kA3f/JAN7/yQDf/8kBCv/EAT3/yQAFAGb/4gBq/90Aa//dAGz/3QBt/90ABwBY/9MAWf/TAFr/0wBq//YAa//2AGz/9gBt//YACgDY/9gA6P/YAOn/4gDu/+IA7//iAPH/4gED/90BCv/EARH/zgE3/8QAAQEH/+wACgBY/9gAWf/YAFr/2ABm/90AZ//iAGj/4gBq/90Aa//dAGz/3QBt/90AGAAB/7oAAv+6AAP/ugAE/7oABf+6AAb/ugAH/7oACP+6AAn/ugAK/7oAC/+hADL/0wBp/+wA/P+hAP3/ugEA/6EBBP+SAQn/tQEO/6YBEP+/ARX/2AEW/9gBHAAAAR//zgAyAFj/yQBZ/8kAWv/JAGr/yQBr/8kAbP/JAG3/yQB+/+wAf//sAID/7ACB/+wAgv/sAIP/7ACE/+wAhf/sAIb/7ACH/+wAiP/sAIn/7ACK/+wAi//sAIz/7ACN/+wAjv/sAI//7ACQ/+wAs//sALT/7AC1/+wAtv/sALf/7AC4/+wAuf/s" +
        "ALr/7AC8/+wAvf/sAMD/7ADY//EA4AAUAOEAFADiABQA4wAUAO7/3QDv//EA8f/xAQP/3QEK/90BFQAjARYAIwE9/+cAQwAB/6EAAv+hAAP/oQAE/6EABf+hAAb/oQAH/6EACP+hAAn/oQAK/6EAC/+IADL/vwBy/+cAc//nAHT/5wB1/+cAdv/nAHf/5wB4/+cAef/nAHr/5wB7/+cAfP/nAH7/4gB//+IAgP/iAIH/4gCC/+IAg//iAIT/4gCF/+IAhv/iAIf/4gCI/+IAif/iAIr/4gCL/+IAjP/iAI3/4gCO/+IAj//iAJD/4gCz/+IAtP/iALX/4gC2/+IAt//iALj/4gC5/+IAuv/iALz/4gC9/+IAwP/iAMX/5wDG/+cAx//nAMj/5wDs/5wA7f/YAO7/3QDw/+IBAf/sAQT/pgEJ/40BDv+rAR//yQEg/9MAnAAMADIADf/iAA7/4gAP/+IAEP/iABH/4gASADIAEwAyABYAMgAXADIAGAAyABkAMgAaADIAGwAyABwAMgAdADIAHgAyAB8AMgAgADIAIf/iACL/4gAk/+IAJQAyACcAMgApADIAKgAyACsAPAAsADIALQAyAC4AMgAvAEYAMQAyADL/2AAzADIANAAyADUAMgA2ADIANwAyADgAMgA5ADIAOwAyADwAMgA9ADIAPgAyAEAAMgBC/+IAQ//iAET/4gBF/+IARv/iAEf/4gBI/+IASf/iAEr/4gBL/+IATP/iAE0AMgBOADIAT//iAFAAMgBRADIAUgAyAFgAFABZABQAWgAUAGYAHgBnAAoAaAAKAGoAGQBrABkAbAAZAG0AGQBy/8kAc//JAHT/yQB1/8kAdv/JAHf/yQB4/8kAef/JAHr/yQB7/8kAfP/JAH7/zwB//88AgP/PAIH/zwCC/88Ag//PAIT/zwCF/88Ahv/PAIf/zwCI/88Aif/PAIr/zwCL/88AjP/PAI3/zwCO/88Aj//PAJD/zwCS" +
        "/9gAk//YAJT/2ACV/9gAmf/tAKz/7QCt/+0Arv/tAK//7QCw/+0Asf/tALP/zwC0/88Atf/PALb/zwC3/88AuP/PALn/zwC6/88AvP/PAL3/zwDA/88Awf/tAML/7QDD/+0AxP/tAMX/4gDG/+IAx//iAMj/4gDo/+wA6//dAOz/vwDt/+IA7v/nAPD/7ADx/90A/P+JAP3/xAEA/4kBBP+/AQf/7AEJ/4gBC//GAQz/xgEN/8YBDv9vARX/qwEW/6sBH/+rASD/zgEnADIBKAAyATH/zgBPAA3/9gAO//YAD//2ABD/9gAR//YAIf/2ACL/9gAk//YAQv/2AEP/9gBE//YARf/2AEb/9gBH//YASP/2AEn/9gBL//YATP/2AE//9gBY/+cAWf/nAFr/5wBm/8QAZ//OAGj/zgBq/7oAa/+6AGz/ugBt/7oAfv/nAH//5wCA/+cAgf/nAIL/5wCD/+cAhP/nAIX/5wCG/+cAh//nAIj/5wCJ/+cAiv/nAIv/5wCM/+cAjf/nAI7/5wCP/+cAkP/nALP/5wC0/+cAtf/nALb/5wC3/+cAuP/nALn/5wC6/+cAvP/nAL3/5wDA/+cA6P/nAO7/3QDv//EA8P/dAPH/4gD9ADIBA//iAQr/fgEL/+IBDP/iAQ3/4gEOAC0BFQAoARYAKAEX/7oBGP+6ARn/ugEa/7oBHf+hAR7/oQADAO//yQEJ/9MBCv/TADUADf/nAA7/5wAP/+cAEP/nABH/5wAh/+cAIv/nACT/5wBC/+cAQ//nAET/5wBF/+cARv/nAEf/5wBI/+cASf/nAEv/5wBM/+cAT//nAFj/xABZ/8QAWv/EAFv/2ABc/9gAXf/YAF7/2ABf/9gAYP/YAGH/2ABi/9gAY//YAGT/2ABl/9gAZv+hAGf/ugBo/7oAav+6AGv/ugBs/7oAbf+6AKMAHgDo/8QA6f/JAOz/yQDt/84A7v+1AO//7ADw/84A8f+6AQP/0wEH" +
        "/6sBCv9lASD/2ABUAAH/7AAC/+wAA//sAAT/7AAF/+wABv/sAAf/7AAI/+wACf/sAAr/7AAN/8QADv/EAA//xAAQ/8QAEf/EACH/xAAi/8QAJP/EAEL/xABD/8QARP/EAEX/xABG/8QAR//EAEj/xABJ/8QAS//EAEz/xABP/8QAcv/TAHP/0wB0/9MAdf/TAHb/0wB3/9MAeP/TAHn/0wB6/9MAe//TAHz/0wB+/9MAf//TAID/0wCB/9MAgv/TAIP/0wCE/9MAhf/TAIb/0wCH/9MAiP/TAIn/0wCK/9MAi//TAIz/0wCN/9MAjv/TAI//0wCQ/9MAs//TALT/0wC1/9MAtv/TALf/0wC4/9MAuf/TALr/0wC8/9MAvf/TAMD/0wDF/+wAxv/sAMf/7ADI/+wAyv/2AMv/9gDM//YA6P/dAOz/3QDu/+IA8P/TAPH/3QEf/90BIP/YADEADf/dAA7/3QAP/90AEP/dABH/3QAh/90AIv/dACT/3QBC/90AQ//dAET/3QBF/90ARv/dAEf/3QBI/90ASf/dAEv/3QBM/90AT//dAH7/zgB//84AgP/OAIH/zgCC/84Ag//OAIT/zgCF/84Ahv/OAIf/zgCI/84Aif/OAIr/zgCL/84AjP/OAI3/zgCO/84Aj//OAJD/zgCz/84AtP/OALX/zgC2/84At//OALj/zgC5/84Auv/OALz/zgC9/84AwP/OABcAAf/OAAL/zgAD/84ABP/OAAX/zgAG/84AB//OAAj/zgAJ/84ACv/OAAv/xABY/+IAWf/iAFr/4gBn/+IAaP/iAGr/zgBr/84AbP/OAG3/zgD8/84A/f/dAQD/zgACAQP/9gEK/6sABwAy/7AA7P+6AO3/3QDw//YBBP+rAQn/nAEf/6sABwAy/7AA7P/OAO3/0wDw/9gBCf+NAR//nAEg/8kAAQDv/90ABQAy/7oA7P/EAO3/4gDvAB4BH/+wADAAAf/VAAL/1QAD" +
        "/9UABP/VAAX/1QAG/9UAB//VAAj/1QAJ/9UACv/VAAv/xABY/84AWf/OAFr/zgBm/8QAZ//TAGj/0wBp/84Aav+rAGv/qwBs/6sAbf+rANn/9gDa//YA3P/sAN3/7ADe/+wA3//sAOn/+wDq/+IA6//sAOz/9gDv/84A8P/xAPz/4gD9/9gBAP/iAQP/4gEH/9gBCf/OAQr/zgEO/8QBEP+/AR3/0wEe/9MBNv/TATf/4gE9/9gALwAN//YADv/2AA//9gAQ//YAEf/2ACH/9gAi//YAJP/2AEL/9gBD//YARP/2AEX/9gBG//YAR//2AEj/9gBJ//YAS//2AEz/9gBP//YAWP/OAFn/zgBa/84AZv/JAGf/3QBo/90Aav+/AGv/vwBs/78Abf+/ANj/9gDZ//YA2v/2ANz/9gDd//YA3v/2AN//9gDs//EA7//xAPH/7AED/9gBB//EAQr/zgEY/+IBGv/iAR3/xAEe/8QBPf/iAAIAaf/sARD/4gABAO8AGQAWAAH/4gAC/+IAA//iAAT/4gAF/+IABv/iAAf/4gAI/+IACf/iAAr/4gBY/8kAWf/JAFr/yQBm/84AZ//OAGj/zgBq/7UAa/+1AGz/tQBt/7UA7//iAQn/2AAbAAH/5wAC/+cAA//nAAT/5wAF/+cABv/nAAf/5wAI/+cACf/nAAr/5wAL/+IAWP/EAFn/xABa/8QAZv+/AGf/5wBo/+cAaf/dAGr/xABr/8QAbP/EAG3/xADc//YA3f/2AN7/9gDf//YA7//sAAIA6f/xAO//7AAFAO//2AD8/8QBAP/EARD/yQEf/8QAAgEQ/9gBH//YAAIICAAEAAAI0gn8ACIAHgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/6QAAAAAAAP/sAAAAAP/2//YAAAAA" +
        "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";
}

// Icons from Microsoft's Fluent UI System Icons (MIT License, Copyright (c) 2020 Microsoft Corporation).
static class Icons
{
    public const string Sun = "M10 2c.28 0 .5.22.5.5v1a.5.5 0 0 1-1 0v-1c0-.28.22-.5.5-.5m0 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8m0-1a3 3 0 1 1 0-6 3 3 0 0 1 0 6m7.5-2.5a.5.5 0 0 0 0-1h-1a.5.5 0 0 0 0 1zM10 16c.28 0 .5.22.5.5v1a.5.5 0 0 1-1 0v-1c0-.28.22-.5.5-.5m-6.5-5.5a.5.5 0 0 0 0-1H2.46a.5.5 0 0 0 0 1zm.65-6.35c.2-.2.5-.2.7 0l1 1a.5.5 0 1 1-.7.7l-1-1a.5.5 0 0 1 0-.7m.7 11.7a.5.5 0 0 1-.7-.7l1-1a.5.5 0 0 1 .7.7zm11-11.7a.5.5 0 0 0-.7 0l-1 1a.5.5 0 0 0 .7.7l1-1a.5.5 0 0 0 0-.7m-.7 11.7a.5.5 0 0 0 .7-.7l-1-1a.5.5 0 0 0-.7.7z";
    public const string Speaker = "M12 3a1 1 0 0 0-1.68-.73l-3.88 3.6A.5.5 0 0 1 6.1 6H3.5C2.67 6 2 6.67 2 7.5v5c0 .83.67 1.5 1.5 1.5h2.6a.5.5 0 0 1 .34.13l3.88 3.6a1 1 0 0 0 1.68-.74zM7.12 6.6 11 3v14l-3.88-3.6A1.5 1.5 0 0 0 6.1 13H3.5a.5.5 0 0 1-.5-.5v-5c0-.28.22-.5.5-.5h2.6c.38 0 .75-.14 1.02-.4m8.14-1.97a.5.5 0 0 1 .7.04 8 8 0 0 1 0 10.66.5.5 0 0 1-.74-.66 7 7 0 0 0 0-9.34.5.5 0 0 1 .04-.7m-1.18 8.3a.5.5 0 0 1-.18-.68 4.5 4.5 0 0 0 0-4.5.5.5 0 1 1 .86-.5 5.5 5.5 0 0 1 0 5.5.5.5 0 0 1-.68.18";
    public const string Next = "M17 3.5a.5.5 0 0 0-1 0v13a.5.5 0 1 0 1 0zM3 4.25c0-1 1.12-1.6 1.95-1.04l8.5 5.71c.73.5.73 1.57 0 2.07l-8.5 5.8A1.25 1.25 0 0 1 3 15.75zm1.39-.2a.25.25 0 0 0-.39.2v11.5c0 .2.23.32.4.2l8.49-5.78a.25.25 0 0 0 0-.42z";
    public const string Swap = "M12.15 3.15c.2-.2.5-.2.7 0l3 3c.2.2.2.5 0 .7l-3 3a.5.5 0 0 1-.7-.7L14.29 7H4.5a.5.5 0 0 1 0-1h9.8l-2.15-2.15a.5.5 0 0 1 0-.7m-4.3 7c.2.2.2.5 0 .7L5.71 13h9.79a.5.5 0 0 1 0 1H5.7l2.15 2.15a.5.5 0 0 1-.7.7l-3-3a.5.5 0 0 1 0-.7l3-3c.2-.2.5-.2.7 0";
    public const string Power = "M10.5 2.5a.5.5 0 0 0-1 0v6a.5.5 0 0 0 1 0zM13.74 4a.5.5 0 1 0-.5.87 6.5 6.5 0 1 1-6.49 0 .5.5 0 1 0-.5-.87 7.5 7.5 0 1 0 7.5 0";
    public const string Screenshot = "M3 5.75A2.75 2.75 0 0 1 5.75 3h8.5A2.75 2.75 0 0 1 17 5.75v8.5A2.75 2.75 0 0 1 14.25 17h-8.5A2.75 2.75 0 0 1 3 14.25zM5.75 4C4.78 4 4 4.78 4 5.75v8.5c0 .97.78 1.75 1.75 1.75h8.5c.97 0 1.75-.78 1.75-1.75v-8.5C16 4.78 15.22 4 14.25 4zm.75 2a.5.5 0 0 0-.5.5v2a.5.5 0 0 1-1 0v-2C5 5.67 5.67 5 6.5 5h2a.5.5 0 0 1 0 1zM6 13.5c0 .28.22.5.5.5h2a.5.5 0 0 1 0 1h-2A1.5 1.5 0 0 1 5 13.5v-2a.5.5 0 0 1 1 0zM13.5 6c.28 0 .5.22.5.5v2a.5.5 0 0 0 1 0v-2c0-.83-.67-1.5-1.5-1.5h-2a.5.5 0 0 0 0 1zm.5 7.5a.5.5 0 0 1-.5.5h-2a.5.5 0 0 0 0 1h2c.83 0 1.5-.67 1.5-1.5v-2a.5.5 0 0 0-1 0z";
    public const string Play = "M17.22 8.69a1.5 1.5 0 0 1 0 2.62l-10 5.5A1.5 1.5 0 0 1 5 15.5v-11A1.5 1.5 0 0 1 7.22 3.2zm-.48 1.75a.5.5 0 0 0 0-.88l-10-5.5A.5.5 0 0 0 6 4.5v11c0 .38.4.62.74.44z";
    public const string MicOff = "M12 5v4.88l.9.9A3 3 0 0 0 13 10V5a3 3 0 0 0-6-.12l1 1V5a2 2 0 1 1 4 0M7 7.7 2.15 2.86a.5.5 0 1 1 .7-.7l15 15a.5.5 0 0 1-.7.7l-3.63-3.62a5.5 5.5 0 0 1-3.02 1.25v2.02a.5.5 0 0 1-1 0v-2.02a5.5 5.5 0 0 1-5-5.48.5.5 0 0 1 1 0 4.5 4.5 0 0 0 7.3 3.52l-1.06-1.07q-.76.53-1.74.55a3 3 0 0 1-3-3zm4.02 4.02L8 8.71V10a2 2 0 0 0 3.02 1.72m3.78.96-.74-.74q.43-.9.44-1.94a.5.5 0 0 1 1 0q-.01 1.48-.7 2.68";
    public const string Mic = "M10 13a3 3 0 0 0 3-3V5a3 3 0 1 0-6 0v5a3 3 0 0 0 3 3m0-1a2 2 0 0 1-2-2V5a2 2 0 1 1 4 0v5a2 2 0 0 1-2 2M5 9.5c.28 0 .5.22.5.5a4.5 4.5 0 1 0 9 0 .5.5 0 0 1 1 0 5.5 5.5 0 0 1-5 5.48v2.02a.5.5 0 0 1-1 0v-2.02a5.5 5.5 0 0 1-5-5.48c0-.28.22-.5.5-.5";
    public const string Lock = "M10 1a4 4 0 0 1 4 4v2.05a2.5 2.5 0 0 1 2 2.45v6a2.5 2.5 0 0 1-2.5 2.5h-7A2.5 2.5 0 0 1 4 15.5v-6c0-1.2.86-2.22 2-2.45V5a4 4 0 0 1 4-4M6.5 8C5.67 8 5 8.67 5 9.5v6c0 .83.67 1.5 1.5 1.5h7c.83 0 1.5-.67 1.5-1.5v-6c0-.83-.67-1.5-1.5-1.5zm3.5 3.5a1 1 0 1 1 0 2 1 1 0 0 1 0-2M10 2a3 3 0 0 0-3 3v2h6V5a3 3 0 0 0-3-3";
    public const string Scrub = "M10.02 5.49a1 1 0 0 1 1.59-.81l5.88 4.31c.68.5.68 1.52 0 2.02l-5.88 4.3a1 1 0 0 1-1.6-.8v-3.16l-5.4 3.97a1 1 0 0 1-1.6-.8V5.48a1 1 0 0 1 1.6-.81l5.4 3.97zm6.88 4.3-5.88-4.3v9.02l5.88-4.3c.13-.1.13-.31 0-.41m-7 0L4.02 5.5v9.02l5.88-4.3c.13-.1.13-.31 0-.41";
    public const string TapL = "M11.5 4a.5.5 0 0 0 0-1h-8a.5.5 0 0 0-.5.5v8a.5.5 0 0 0 1 0V4.7l12.15 12.15a.5.5 0 0 0 .7-.7L4.71 4z";
    public const string TapR = "M8.5 4a.5.5 0 1 1 0-1h8c.28 0 .5.22.5.5v8a.5.5 0 0 1-1 0V4.7L3.85 16.86a.5.5 0 0 1-.7-.7L15.29 4z";
    public const string Speed = "M10 2a8 8 0 0 1 5.44 13.87l-.08.06a.5.5 0 0 1-.6-.8l.25-.24a7 7 0 0 0 1.97-4.39h-1.5A.5.5 0 0 1 15 10c0-.27.2-.5.48-.5h1.5a7 7 0 0 0-6.48-6.48v1.5A.5.5 0 0 1 10 5c-.27 0-.5-.2-.5-.48v-1.5A7 7 0 0 0 5.42 4.7l1.06 1.06c.2.2.17.5-.02.7-.18.18-.5.2-.69.01L4.71 5.42A7 7 0 0 0 3.02 9.5h1.5c.27 0 .48.23.48.5s-.2.5-.48.5h-1.5c.12 1.7.85 3.24 1.97 4.39l.25.24.07.08a.5.5 0 0 1-.75.66A8 8 0 0 1 10 2m3.2 4.1a.5.5 0 0 1 .74.64l-.01.01-.02.04-.08.14a195 195 0 0 1-2.1 3.64l-.37.6q-.15.24-.3.39a1.5 1.5 0 0 1-2.12-2.12c.12-.12.46-.4.86-.72a153 153 0 0 1 3.23-2.5q.08-.05.12-.09l.04-.02";
    public const string Chevron = "M15.85 7.65c.2.2.2.5 0 .7l-5.46 5.49a.55.55 0 0 1-.78 0L4.15 8.35a.5.5 0 1 1 .7-.7L10 12.8l5.15-5.16c.2-.2.5-.2.7 0";
    public const string Width = "M18 4a.5.5 0 0 0-1 0v11a.5.5 0 0 0 1 0zM3 4a.5.5 0 0 0-1 0v11a.5.5 0 0 0 1 0zm11.85 5.15c.2.2.2.5 0 .7l-2 2a.5.5 0 0 1-.7-.7L13.29 10H6.71l1.14 1.15a.5.5 0 0 1-.7.7l-2-2a.5.5 0 0 1 0-.7l2-2a.5.5 0 1 1 .7.7L6.71 9h6.58l-1.14-1.15a.5.5 0 0 1 .7-.7z";
    public const string Off = "M18 10a8 8 0 1 1-16 0 8 8 0 0 1 16 0m-1 0c0-1.75-.64-3.36-1.7-4.58l-9.88 9.87A7 7 0 0 0 17 10M4.7 14.58l9.88-9.87a7 7 0 0 0-9.87 9.87";
    public const string Settings = "M1.91 7.38A8.5 8.5 0 0 1 3.7 4.3a.5.5 0 0 1 .54-.13l1.92.68a1 1 0 0 0 1.32-.76l.36-2a.5.5 0 0 1 .4-.4 9 9 0 0 1 3.55 0q.32.08.38.4l.37 2a1 1 0 0 0 1.32.76l1.92-.68a.5.5 0 0 1 .54.13 8.5 8.5 0 0 1 1.78 3.08q.08.31-.15.54l-1.56 1.32a1 1 0 0 0 0 1.52l1.56 1.32a.5.5 0 0 1 .15.54 8.5 8.5 0 0 1-1.78 3.08.5.5 0 0 1-.54.13l-1.92-.68a1 1 0 0 0-1.32.76l-.37 2a.5.5 0 0 1-.38.4 8.5 8.5 0 0 1-3.56 0 .5.5 0 0 1-.39-.4l-.36-2a1 1 0 0 0-1.32-.76l-1.92.68a.5.5 0 0 1-.54-.13 8.5 8.5 0 0 1-1.78-3.08.5.5 0 0 1 .15-.54l1.56-1.32a1 1 0 0 0 0-1.52L2.06 7.92a.5.5 0 0 1-.15-.54m1.06 0 1.3 1.1a2 2 0 0 1 0 3.04l-1.3 1.1q.45 1.19 1.25 2.16l1.6-.58a2 2 0 0 1 2.63 1.53l.3 1.67a8 8 0 0 0 2.5 0l.3-1.67a2 2 0 0 1 2.64-1.53l1.6.58a8 8 0 0 0 1.24-2.16l-1.3-1.1a2 2 0 0 1 0-3.04l1.3-1.1a8 8 0 0 0-1.25-2.16l-1.6.58a2 2 0 0 1-2.63-1.53l-.3-1.67a8 8 0 0 0-2.5 0l-.3 1.67A2 2 0 0 1 5.81 5.8l-1.6-.58a8 8 0 0 0-1.24 2.16M7.5 10a2.5 2.5 0 1 1 5 0 2.5 2.5 0 0 1-5 0m1 0a1.5 1.5 0 1 0 3 0 1.5 1.5 0 0 0-3 0";
    public const string Pause = "M5 2a2 2 0 0 0-2 2v12c0 1.1.9 2 2 2h2a2 2 0 0 0 2-2V4a2 2 0 0 0-2-2zM4 4a1 1 0 0 1 1-1h2a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1zm9-2a2 2 0 0 0-2 2v12c0 1.1.9 2 2 2h2a2 2 0 0 0 2-2V4a2 2 0 0 0-2-2zm-1 2a1 1 0 0 1 1-1h2a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1h-2a1 1 0 0 1-1-1z";
    public const string Rocket = "M10.76 6.43a2 2 0 1 1 2.82 2.82 2 2 0 0 1-2.82-2.82m2.11.7a1 1 0 1 0-1.4 1.42 1 1 0 0 0 1.4-1.42m-1.12 7.37a1.5 1.5 0 0 1-1.7-.3l-.61-.6-.74 1.22a.5.5 0 0 1-.78.1L5.1 12.09a.5.5 0 0 1 .1-.79l1.22-.73-.61-.6a1.5 1.5 0 0 1-.3-1.71L4.38 7.14a.5.5 0 0 1 0-.7l1.06-1.07a3 3 0 0 1 3.42-.59l.93-.93a6.3 6.3 0 0 1 6.33-1.56c.76.24 1.36.83 1.6 1.6a6.3 6.3 0 0 1-1.56 6.32l-.94.94a3 3 0 0 1-.58 3.41l-1.06 1.06a.5.5 0 0 1-.71 0zm4.08-11.26a5.3 5.3 0 0 0-5.33 1.31l-.81.82-.7.7h-.01L6.86 8.2l-.4.4a.5.5 0 0 0 .05.66l4.24 4.24c.18.18.46.2.66.05l.4-.4 2.12-2.12.7-.71.82-.81a5.3 5.3 0 0 0 1.31-5.33c-.14-.45-.49-.8-.93-.94m-3.31 10.62.7.7.7-.7a2 2 0 0 0 .53-1.93zm-4.44-8.3a2 2 0 0 0-1.93.52l-.7.7.7.71zm.63 7.31L7.14 11.3l-.89.53 1.93 1.93zm-2.9 2.04a.5.5 0 1 0-.71-.7l-1.77 1.76a.5.5 0 1 0 .7.71zM4.38 12.8c.2.2.2.51 0 .7l-.71.72a.5.5 0 0 1-.7-.71l.7-.71c.2-.2.51-.2.7 0m2.83 3.54a.5.5 0 0 0-.7-.71l-.72.7a.5.5 0 1 0 .7.72z";
    public const string Exit = "M10 2a8 8 0 1 1 0 16 8 8 0 0 1 0-16m0 1a7 7 0 1 0 0 14 7 7 0 0 0 0-14M7.8 7.11l.08.06L10 9.3l2.12-2.12a.5.5 0 0 1 .64-.06l.07.06c.17.18.2.44.06.64l-.06.07L10.7 10l2.12 2.12c.17.17.2.44.06.64l-.06.07a.5.5 0 0 1-.64.06l-.07-.06L10 10.7l-2.12 2.12a.5.5 0 0 1-.64.06l-.07-.06a.5.5 0 0 1-.06-.64l.06-.07L9.3 10 7.17 7.88a.5.5 0 0 1-.06-.64l.06-.07a.5.5 0 0 1 .64-.06";
    public const string Swipe = "M2 6c0-1.1.9-2 2-2h12a2 2 0 0 1 2 2v7a2 2 0 0 1-1.16 1.82 2 2 0 0 0-.28-.38l-.45-.45A1 1 0 0 0 17 13V6a1 1 0 0 0-1-1H4a1 1 0 0 0-1 1v7a1 1 0 0 0 1 1h5v1H4a2 2 0 0 1-2-2zm8.85 4.15a.5.5 0 0 0-.85.35v7a.5.5 0 0 0 .91.29l1.57-2.25 2.94.45a.5.5 0 0 0 .43-.84zM11 15.9v-4.2l3.07 3.06-1.74-.26a.5.5 0 0 0-.49.2z";
    public const string Tabs = "M4.5 2A2.5 2.5 0 0 0 2 4.5v8A2.5 2.5 0 0 0 4.5 15h8a2.5 2.5 0 0 0 2.5-2.5v-8A2.5 2.5 0 0 0 12.5 2zM14 4.5V5H7.5a.5.5 0 0 1-.5-.5V3h5.5c.83 0 1.5.67 1.5 1.5m-8 0C6 5.33 6.67 6 7.5 6H14v6.5c0 .83-.67 1.5-1.5 1.5h-8A1.5 1.5 0 0 1 3 12.5v-8C3 3.67 3.67 3 4.5 3H6zM7.5 18a2.5 2.5 0 0 1-2.45-2h1.04c.2.58.76 1 1.41 1H14a3 3 0 0 0 3-3V7.5c0-.65-.42-1.2-1-1.41V5.05a2.5 2.5 0 0 1 2 2.45V14a4 4 0 0 1-4 4z";
    public const string Desktops = "M4 2a2 2 0 0 0-2 2v9c0 1.1.9 2 2 2h3v2H5.5a.5.5 0 0 0 0 1h9a.5.5 0 0 0 0-1H13v-2h3a2 2 0 0 0 2-2V4a2 2 0 0 0-2-2zm8 13v2H8v-2zM3 4a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z";
    public const string Open = "M6 4a2 2 0 0 0-2 2v8c0 1.1.9 2 2 2h8a2 2 0 0 0 2-2v-2.5a.5.5 0 0 1 1 0V14a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3V6a3 3 0 0 1 3-3h2.5a.5.5 0 0 1 0 1zm5-.5c0-.28.22-.5.5-.5h5c.28 0 .5.22.5.5v5a.5.5 0 0 1-1 0V4.7l-4.15 4.15a.5.5 0 0 1-.7-.7L15.29 4H11.5a.5.5 0 0 1-.5-.5";
    public const string App = "M4.5 17A1.5 1.5 0 0 1 3 15.65V4.5c0-.78.6-1.42 1.36-1.5H9c.78 0 1.42.6 1.5 1.36v.4l2.19-2.27a1.5 1.5 0 0 1 2-.14l.12.1 2.76 2.72c.55.55.6 1.42.11 2.02l-.1.11-2.31 2.2h.23c.78 0 1.42.6 1.5 1.36v4.64c0 .78-.6 1.42-1.36 1.5H4.5m5-6.5H4v5c0 .22.14.4.33.47l.08.02.09.01h5zm6 0h-5V16h5a.5.5 0 0 0 .5-.4V11a.5.5 0 0 0-.41-.5zm-5-2.79V9.5h1.79zM9 4.01H4.5a.5.5 0 0 0-.5.4v5.1h5.5v-5a.5.5 0 0 0-.33-.48l-.08-.02zm5.12-.84a.5.5 0 0 0-.64-.05l-.07.06-2.62 2.71a.5.5 0 0 0-.05.63l.06.07 2.61 2.62c.17.17.43.2.62.07l.08-.06 2.76-2.63a.5.5 0 0 0 .05-.64l-.05-.06z";
    public const string Add = "M10 2.5c.28 0 .5.22.5.5v6.5H17a.5.5 0 0 1 0 1h-6.5V17a.5.5 0 0 1-1 0v-6.5H3a.5.5 0 0 1 0-1h6.5V3c0-.28.22-.5.5-.5";
    public const string Keyboard = "M5 12.5c0-.28.22-.5.5-.5h9a.5.5 0 0 1 0 1h-9a.5.5 0 0 1-.5-.5M11.5 8a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5m3.75-.75a.75.75 0 1 1-1.5 0 .75.75 0 0 1 1.5 0M5.5 8a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5m2.25 1.75a.75.75 0 1 1-1.5 0 .75.75 0 0 1 1.5 0m2.25.75A.75.75 0 1 0 10 9a.75.75 0 0 0 0 1.5m3.76-.75a.75.75 0 1 1-1.5 0 .75.75 0 0 1 1.5 0M8.5 8a.75.75 0 1 0 0-1.5.75.75 0 0 0 0 1.5M2 5.5C2 4.67 2.67 4 3.5 4h13c.83 0 1.5.67 1.5 1.5v8c0 .83-.67 1.5-1.5 1.5h-13A1.5 1.5 0 0 1 2 13.5zM3.5 5a.5.5 0 0 0-.5.5v8c0 .28.22.5.5.5h13a.5.5 0 0 0 .5-.5v-8a.5.5 0 0 0-.5-.5z";
    public const string Folder = "M4.5 3A2.5 2.5 0 0 0 2 5.5v9A2.5 2.5 0 0 0 4.5 17h11a2.5 2.5 0 0 0 2.5-2.5v-7A2.5 2.5 0 0 0 15.5 5H9.7L8.23 3.51A1.8 1.8 0 0 0 6.98 3zM3 5.5C3 4.67 3.67 4 4.5 4h2.48q.32 0 .53.22L8.8 5.5 7.44 6.85a.5.5 0 0 1-.35.15H3zM3 8h4.09c.4 0 .78-.16 1.06-.44L9.7 6h5.79c.83 0 1.5.67 1.5 1.5v7c0 .83-.67 1.5-1.5 1.5h-11A1.5 1.5 0 0 1 3 14.5z";
    public const string File = "M6 2a2 2 0 0 0-2 2v12c0 1.1.9 2 2 2h8a2 2 0 0 0 2-2V7.41c0-.4-.16-.78-.44-1.06l-3.91-3.91A1.5 1.5 0 0 0 10.59 2zM5 4a1 1 0 0 1 1-1h4v3.5c0 .83.67 1.5 1.5 1.5H15v8a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1zm9.8 3h-3.3a.5.5 0 0 1-.5-.5V3.2z";
    public const string Globe = "M10 18a8 8 0 1 0 0-16 8 8 0 0 0 0 16m0-15c.66 0 1.4.59 2.02 1.9q.33.71.56 1.6H7.42q.23-.89.56-1.6C8.59 3.6 9.34 3 10 3M7.07 4.49q-.4.9-.68 2.01H3.94A7 7 0 0 1 7.7 3.38q-.36.5-.64 1.1M6.2 7.5a16 16 0 0 0 0 5H3.46a7 7 0 0 1 0-5zm.2 6q.26 1.12.68 2.01.28.61.64 1.1a7 7 0 0 1-3.77-3.11zm1.03 0h5.16a9 9 0 0 1-.56 1.6C11.41 16.4 10.66 17 10 17s-1.4-.59-2.02-1.9q-.33-.71-.56-1.6m5.37-1H7.21a15 15 0 0 1 0-5h5.58a15 15 0 0 1 0 5m.82 1h2.45a7 7 0 0 1-3.77 3.12q.36-.5.64-1.1.4-.9.68-2.02m2.93-1h-2.73a16 16 0 0 0 0-5h2.73a7 7 0 0 1 0 5m-4.25-9.12a7 7 0 0 1 3.77 3.12h-2.45a11 11 0 0 0-.68-2.01q-.28-.61-.64-1.1";
    public const string Meeting = "M4.5 4A2.5 2.5 0 0 0 2 6.5v7A2.5 2.5 0 0 0 4.5 16h6a2.5 2.5 0 0 0 2.5-2.5v-7A2.5 2.5 0 0 0 10.5 4h-6ZM4.5 5h6c.83 0 1.5.67 1.5 1.5v7c0 .83-.67 1.5-1.5 1.5h-6A1.5 1.5 0 0 1 3 13.5v-7C3 5.67 3.67 5 4.5 5ZM14 8.4l3.2-2.2c.33-.23.8 0 .8.41v6.78c0 .41-.47.64-.8.41L14 11.6V8.4Z";
    public const string Video = "M8.77 7.08A.5.5 0 0 0 8 7.5v5.15a.5.5 0 0 0 .78.42l4-2.65a.5.5 0 0 0-.01-.84zM4.5 3A2.5 2.5 0 0 0 2 5.5v9A2.5 2.5 0 0 0 4.5 17h11a2.5 2.5 0 0 0 2.5-2.5v-9A2.5 2.5 0 0 0 15.5 3zM3 5.5C3 4.67 3.67 4 4.5 4h11c.83 0 1.5.67 1.5 1.5v9c0 .83-.67 1.5-1.5 1.5h-11A1.5 1.5 0 0 1 3 14.5z";
    public const string Remove = "M8.5 4h3a1.5 1.5 0 0 0-3 0m-1 0a2.5 2.5 0 0 1 5 0h5a.5.5 0 0 1 0 1h-1.05l-1.2 10.34A3 3 0 0 1 12.27 18H7.73a3 3 0 0 1-2.98-2.66L3.55 5H2.5a.5.5 0 0 1 0-1zM5.74 15.23A2 2 0 0 0 7.73 17h4.54a2 2 0 0 0 1.99-1.77L15.44 5H4.56zM8.5 7.5c.28 0 .5.22.5.5v6a.5.5 0 0 1-1 0V8c0-.28.22-.5.5-.5M12 8a.5.5 0 0 0-1 0v6a.5.5 0 0 0 1 0z";
    public const string Home = "M9 2.39a1.5 1.5 0 0 1 2 0l5.5 4.94c.32.28.5.69.5 1.12v7.05c0 .83-.67 1.5-1.5 1.5H13a1.5 1.5 0 0 1-1.5-1.5V12a.5.5 0 0 0-.5-.5H9a.5.5 0 0 0-.5.5v3.5c0 .83-.67 1.5-1.5 1.5H4.5A1.5 1.5 0 0 1 3 15.5V8.45c0-.43.18-.84.5-1.12zm1.33.74a.5.5 0 0 0-.66 0l-5.5 4.94a.5.5 0 0 0-.17.38v7.05c0 .28.22.5.5.5H7a.5.5 0 0 0 .5-.5V12c0-.83.67-1.5 1.5-1.5h2c.83 0 1.5.67 1.5 1.5v3.5c0 .28.22.5.5.5h2.5a.5.5 0 0 0 .5-.5V8.45a.5.5 0 0 0-.17-.38z";
    public const string Info = "M10.5 8.91a.5.5 0 0 0-1 .09v4.6a.5.5 0 0 0 1-.1V8.91m.3-2.16a.75.75 0 1 0-1.5 0 .75.75 0 0 0 1.5 0M18 10a8 8 0 1 0-16 0 8 8 0 0 0 16 0M3 10a7 7 0 1 1 14 0 7 7 0 0 1-14 0";
    public const string Reset = "M5.85 2.65c.2.2.2.5 0 .7L4.21 5H11a6 6 0 1 1-6 6 .5.5 0 0 1 1 0 5 5 0 1 0 5-5H4.2l1.65 1.65a.5.5 0 1 1-.7.7l-2.5-2.5a.5.5 0 0 1 0-.7l2.5-2.5c.2-.2.5-.2.7 0";
    public const string Close = "M4.15 4.15a.5.5 0 0 1 .7 0L10 9.29l5.15-5.14a.5.5 0 0 1 .7.7L10.71 10l5.14 5.15a.5.5 0 0 1-.7.7L10 10.71l-5.15 5.14a.5.5 0 0 1-.7-.7L9.29 10 4.15 4.85a.5.5 0 0 1 0-.7";
    public const string Sparkle = "M7.4 12.8a1.04 1.04 0 0 0 1.59-.51l.45-1.37a2.3 2.3 0 0 1 1.47-1.48l1.4-.45A1.04 1.04 0 0 0 12.25 7l-1.37-.45A2.3 2.3 0 0 1 9.4 5.08L8.95 3.7a1 1 0 0 0-.82-.68 1.04 1.04 0 0 0-1.15.7l-.46 1.4a2.3 2.3 0 0 1-1.44 1.45L3.7 7a1.04 1.04 0 0 0 .02 1.97l1.37.45a2.3 2.3 0 0 1 1.48 1.48l.46 1.4q.1.3.38.5m.08-7.4.53-1.38.44 1.37a3.3 3.3 0 0 0 2.12 2.12l1.4.53-1.38.45a3.3 3.3 0 0 0-2.11 2.11l-.53 1.38-.45-1.38a3.3 3.3 0 0 0-2.1-2.12L4 7.96 5.4 7.5a3.4 3.4 0 0 0 2.08-2.12m6.06 11.45a.8.8 0 0 0 1.22-.4l.25-.76a1.1 1.1 0 0 1 .68-.68l.77-.25a.8.8 0 0 0-.02-1.52l-.77-.25a1.1 1.1 0 0 1-.68-.68l-.25-.77a.8.8 0 0 0-1.52.01l-.24.76a1.1 1.1 0 0 1-.67.68l-.77.25a.8.8 0 0 0 0 1.52l.77.25a1.1 1.1 0 0 1 .68.68l.25.77q.09.25.3.4m-.92-2.8-.18-.05.19-.06a2.1 2.1 0 0 0 1.3-1.32l.06-.18.05.18a2 2 0 0 0 1.32 1.32l.2.06-.18.06a2 2 0 0 0-1.32 1.32l-.06.18-.06-.18a2 2 0 0 0-1.32-1.32";
    static readonly Dictionary<string, GraphicsPath> cache = new Dictionary<string, GraphicsPath>();

    public static void Draw(Graphics g, string icon, Color c, float cx, float cy, float size)
    {
        GraphicsPath p;
        if (!cache.TryGetValue(icon, out p)) { p = Parse(icon); cache[icon] = p; }
        GraphicsState st = g.Save();
        Ui.Smooth(g);
        g.TranslateTransform(cx - size / 2, cy - size / 2);
        g.ScaleTransform(size / 20f, size / 20f);
        using (SolidBrush b = new SolidBrush(c)) g.FillPath(b, p);
        g.Restore(st);
    }

    // Small SVG path reader: M L H V C S Q T A Z, absolute and relative.
    static string d;
    static int at;
    static bool More()
    {
        while (at < d.Length && (d[at] == ' ' || d[at] == ',')) at++;
        return at < d.Length && !char.IsLetter(d[at]);
    }
    static double Num()
    {
        More();
        int s = at;
        if (d[at] == '-' || d[at] == '+') at++;
        bool dot = false;
        while (at < d.Length && (char.IsDigit(d[at]) || (d[at] == '.' && !dot))) { if (d[at] == '.') dot = true; at++; }
        return double.Parse(d.Substring(s, at - s), System.Globalization.CultureInfo.InvariantCulture);
    }
    static bool Flag() { More(); return d[at++] == '1'; }

    static GraphicsPath Parse(string text)
    {
        d = text; at = 0;
        GraphicsPath p = new GraphicsPath(FillMode.Winding);
        double x = 0, y = 0, sx = 0, sy = 0, cx = 0, cy = 0;
        char cmd = 'M', prev = ' ';
        while (true)
        {
            if (!More())
            {
                if (at >= d.Length) break;
                cmd = d[at++];
                if (cmd == 'z' || cmd == 'Z') { p.CloseFigure(); x = sx; y = sy; prev = 'Z'; continue; }
            }
            bool rel = char.IsLower(cmd);
            double ox = rel ? x : 0, oy = rel ? y : 0, nx = x, ny = y;
            char k = char.ToUpperInvariant(cmd);
            if (k == 'M')
            {
                x = sx = ox + Num(); y = sy = oy + Num();
                p.StartFigure();
                cmd = rel ? 'l' : 'L';
                prev = 'M';
                continue;
            }
            if (k == 'L') { nx = ox + Num(); ny = oy + Num(); p.AddLine((float)x, (float)y, (float)nx, (float)ny); }
            else if (k == 'H') { nx = ox + Num(); p.AddLine((float)x, (float)y, (float)nx, (float)y); }
            else if (k == 'V') { ny = oy + Num(); p.AddLine((float)x, (float)y, (float)x, (float)ny); }
            else if (k == 'C' || k == 'S')
            {
                double ax, ay;
                if (k == 'C') { ax = ox + Num(); ay = oy + Num(); }
                else if (prev == 'C' || prev == 'S') { ax = 2 * x - cx; ay = 2 * y - cy; }
                else { ax = x; ay = y; }
                cx = ox + Num(); cy = oy + Num(); nx = ox + Num(); ny = oy + Num();
                p.AddBezier((float)x, (float)y, (float)ax, (float)ay, (float)cx, (float)cy, (float)nx, (float)ny);
            }
            else if (k == 'Q' || k == 'T')
            {
                if (k == 'Q') { cx = ox + Num(); cy = oy + Num(); }
                else if (prev == 'Q' || prev == 'T') { cx = 2 * x - cx; cy = 2 * y - cy; }
                else { cx = x; cy = y; }
                nx = ox + Num(); ny = oy + Num();
                p.AddBezier((float)x, (float)y, (float)(x + (cx - x) * 2 / 3), (float)(y + (cy - y) * 2 / 3),
                    (float)(nx + (cx - nx) * 2 / 3), (float)(ny + (cy - ny) * 2 / 3), (float)nx, (float)ny);
            }
            else if (k == 'A')
            {
                double rx = Num(), ry = Num(); Num();
                bool large = Flag(), sweep = Flag();
                nx = ox + Num(); ny = oy + Num();
                Arc(p, x, y, rx, ry, large, sweep, nx, ny);
            }
            else break;
            x = nx; y = ny; prev = k;
        }
        return p;
    }
    static void Arc(GraphicsPath p, double x1, double y1, double rx, double ry, bool large, bool sweep, double x2, double y2)
    {
        double dx = (x1 - x2) / 2, dy = (y1 - y2) / 2;
        if ((dx == 0 && dy == 0) || rx == 0 || ry == 0) return;
        double l = dx * dx / (rx * rx) + dy * dy / (ry * ry);
        if (l > 1) { rx *= Math.Sqrt(l); ry *= Math.Sqrt(l); }
        double den = rx * rx * dy * dy + ry * ry * dx * dx;
        double q = Math.Sqrt(Math.Max(0, (rx * rx * ry * ry - den) / den)) * (large == sweep ? -1 : 1);
        double cx = q * rx * dy / ry, cy = -q * ry * dx / rx;
        double a = Math.Atan2((dy - cy) / ry, (dx - cx) / rx), b = Math.Atan2((-dy - cy) / ry, (-dx - cx) / rx) - a;
        if (sweep && b < 0) b += 2 * Math.PI;
        if (!sweep && b > 0) b -= 2 * Math.PI;
        cx += (x1 + x2) / 2; cy += (y1 + y2) / 2;
        p.AddArc((float)(cx - rx), (float)(cy - ry), (float)(2 * rx), (float)(2 * ry), (float)(a * 180 / Math.PI), (float)(b * 180 / Math.PI));
    }
}

// Moves a value smoothly towards a target.
class Tween
{
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly Action<float> step;
    readonly int ms;
    Stopwatch clock;
    float from, to;
    public float Value;
    public Action Done;
    public Tween(float start, int ms, Action<float> step)
    {
        Value = to = start; this.ms = ms; this.step = step;
        timer.Interval = 15;
        timer.Tick += delegate
        {
            float t = Math.Min(1, clock.ElapsedMilliseconds / (float)this.ms), e = 1 - (1 - t) * (1 - t) * (1 - t);
            Value = t >= 1 ? to : from + (to - from) * e;
            if (t >= 1) timer.Stop();
            this.step(Value);
            if (t >= 1 && Done != null) Done();
        };
    }
    public void To(float target)
    {
        if (target == to && !timer.Enabled && Value == to) return;
        from = Value; to = target;
        if (!SystemInformation.UIEffectsEnabled) { Value = to; step(to); if (Done != null) Done(); return; }
        clock = Stopwatch.StartNew();
        timer.Start();
    }
    public void Jump(float v) { timer.Stop(); Value = from = to = v; }
}

// Rounded pop-up menu with a marker beside the current choice.
class FlyMenu : ContextMenuStrip
{
    class Look : ToolStripRenderer
    {
        protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e) 
        {
            // Highlights are drawn here so they span the whole menu.
            Graphics g = e.Graphics;
            g.Clear(Ui.Card);
            Ui.Smooth(g);
            foreach (ToolStripItem item in e.ToolStrip.Items)
            {
                ToolStripMenuItem i = item as ToolStripMenuItem;
                if (i == null || !(i.Selected || i.Checked)) continue;
                Rectangle b = i.Bounds;
                Ui.Fill(g, Ui.Hover, Ui.S(4), b.Top + Ui.S(1), e.ToolStrip.Width - Ui.S(8), b.Height - Ui.S(2), Ui.S(4));
                if (i.Checked) Ui.Fill(g, Ui.Accent, Ui.S(4), b.Top + b.Height / 2f - Ui.S(8), Ui.S(3), Ui.S(16), Ui.S(2));
            }
        }
        protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e) { }
        protected override void OnRenderImageMargin(ToolStripRenderEventArgs e) { }
        protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) { }
        protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
        {
            using (SolidBrush b = new SolidBrush(Ui.Border)) e.Graphics.FillRectangle(b, 0, e.Item.Height / 2, e.Item.Width, Math.Max(1, Ui.S(1)));
        }
        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) { }
        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
        {
            string icon = e.Item.Tag as string;
            if (icon != null) Icons.Draw(e.Graphics, icon, Ui.Text, Ui.S(26), e.Item.Height / 2f, Ui.S(18));
            int x = icon == null ? Ui.S(16) : Ui.S(46);
            Ui.Write(e.Graphics, e.Item.Text, e.TextFont, Ui.Text, new Rectangle(x, 0, e.Item.Width - x - Ui.S(8), e.Item.Height), TextFormatFlags.Left);
        }
    }
    public FlyMenu()
    {
        Renderer = new Look();
        Font = Ui.Font(14, false);
        ShowImageMargin = false;
        ShowCheckMargin = false;
        DropShadowEnabled = false;
        Padding = new Padding(0, Ui.S(4), 0, Ui.S(4));
    }
    public ToolStripMenuItem Add(string text, string icon, Action click)
    {
        ToolStripMenuItem i = new ToolStripMenuItem(text);
        i.Tag = icon;
        i.AutoSize = false;
        i.Size = new Size(Ui.S(220), Ui.S(36));
        i.Click += delegate { click(); };
        Items.Add(i);
        return i;
    }
    protected override void OnMouseMove(MouseEventArgs e) { base.OnMouseMove(e); Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); Invalidate(); }
    protected override bool ProcessDialogKey(Keys k) { bool done = base.ProcessDialogKey(k); Invalidate(); return done; }
    public override Size GetPreferredSize(Size proposed)
    {
        // Windows reserves room for shortcut keys, which this menu doesn't have.
        int left = Items.Count > 0 ? Math.Max(0, Items[0].Bounds.Left) : 0;
        return new Size(Ui.S(220) + 2 * left, base.GetPreferredSize(proposed).Height);
    }
    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        Native.Dwm(Handle, 33, 2);
    }
}

// Shared drawing for one line inside a card: icon, label, and room for something on the right.
static class Row
{
    public static readonly Font Label = Ui.Font(14, false);
    public static void Draw(Graphics g, Control c, string icon, bool hover, int right)
    {
        g.Clear(Ui.Card);
        Ui.Smooth(g);
        if (hover) Ui.Fill(g, Ui.Hover, 0, 0, c.Width, c.Height, Ui.S(5));
        Icons.Draw(g, icon, Ui.Text, Ui.S(22), c.Height / 2f, Ui.S(20));
        Ui.Write(g, c.Text, Label, Ui.Text, new Rectangle(Ui.S(46), 0, Math.Max(1, right - Ui.S(54)), c.Height), TextFormatFlags.Left);
    }
    public static void Focus(Graphics g, Control c)
    {
        using (GraphicsPath p = Ui.Round(Ui.S(1), Ui.S(1), c.Width - Ui.S(2) - 1, c.Height - Ui.S(2) - 1, Ui.S(5))) using (Pen n = new Pen(Ui.Text, Ui.Scale * 1.5f)) g.DrawPath(n, p);
    }
    public const ControlStyles Styles = ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable;
}

// Based on CheckBox so the keyboard and screen readers work.
class Toggle : CheckBox
{
    readonly string icon;
    readonly Tween knob;
    bool hover;
    public Toggle(string icon, string text, bool on)
    {
        this.icon = icon;
        Text = text;
        AutoSize = false;
        Checked = on;
        knob = new Tween(on ? 1 : 0, 160, delegate { Invalidate(); });
        SetStyle(Row.Styles, true);
    }
    protected override void OnCheckedChanged(EventArgs e) { if (knob != null) knob.To(Checked ? 1 : 0); base.OnCheckedChanged(e); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        float w = Ui.S(40), h = Ui.S(20), x = Width - w - Ui.S(12), y = (Height - h) / 2, t = knob.Value;
        Row.Draw(g, this, icon, hover, (int)x);
        Color back = hover ? Ui.Hover : Ui.Card;
        Ui.Fill(g, Ui.Mix(Ui.Track, Ui.Solid, t), x, y, w, h, h / 2);
        float b = Ui.Scale * 1.2f;
        if (t < 1) Ui.Fill(g, Ui.Mix(back, Ui.Solid, t), x + b, y + b, w - 2 * b, h - 2 * b, h / 2);
        float d = Ui.S(hover ? 14 : 12), cx = x + h / 2 + (w - h) * t;
        using (SolidBrush k = new SolidBrush(Ui.Mix(Ui.Muted, Ui.OnAccent, t))) g.FillEllipse(k, cx - d / 2, y + h / 2 - d / 2, d, d);
        if (Focused && ShowFocusCues) Row.Focus(g, this);
    }
}

class Choice : Control
{
    readonly string icon;
    readonly string[] names;
    readonly FlyMenu menu = new FlyMenu();
    int index;
    bool hover, keys;
    public event Action<int> Picked;
    public Func<string> Display;
    public int Index { get { return index; } set { index = value; AccessibleName = Text + ": " + Shown; Invalidate(); } }
    string Shown { get { return Display == null ? names[index] : Display(); } }
    public Choice(string icon, string text, string[] names, string[] icons, int index)
    {
        this.icon = icon; this.names = names; this.index = index;
        Text = text;
        AccessibleRole = AccessibleRole.ComboBox;
        AccessibleName = text + ": " + names[index];
        TabStop = true;
        SetStyle(Row.Styles, true);
        for (int i = 0; i < names.Length; i++)
        {
            int n = i;
            menu.Add(names[i], icons[i], delegate { Pick(n); });
        }
    }
    void Pick(int n)
    {
        Index = n;
        if (Picked != null) Picked(n);
        AccessibleName = Text + ": " + Shown;
    }
    void Open()
    {
        for (int i = 0; i < names.Length; i++) ((ToolStripMenuItem)menu.Items[i]).Checked = i == index;
        menu.Show(this, new Point(Width - menu.PreferredSize.Width, Height));
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); }
    protected override void OnMouseDown(MouseEventArgs e) { keys = false; Focus(); }
    protected override void OnMouseUp(MouseEventArgs e) { if (e.Button == MouseButtons.Left && ClientRectangle.Contains(e.Location)) Open(); }
    protected override bool IsInputKey(Keys k) { return k == Keys.Down || base.IsInputKey(k); }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter || e.KeyCode == Keys.Down) Open();
        base.OnKeyDown(e);
    }
    protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Tab) keys = true; Invalidate(); base.OnKeyUp(e); }
    protected override void OnLostFocus(EventArgs e) { keys = false; Invalidate(); base.OnLostFocus(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        int need = TextRenderer.MeasureText(g, Shown, Row.Label, Size.Empty, TextFormatFlags.NoPadding).Width;
        int right = Width - Ui.S(36), x = Math.Max(right - need - Ui.S(2), Ui.S(150));
        Row.Draw(g, this, icon, hover, x);
        Ui.Write(g, Shown, Row.Label, Ui.Muted, new Rectangle(x, 0, right - x, Height), TextFormatFlags.Right);
        Icons.Draw(g, Icons.Chevron, Ui.Muted, Width - Ui.S(20), Height / 2f, Ui.S(14));
        if (Focused && keys) Row.Focus(g, this);
    }
}

// A row that does something when clicked.
class ActionRow : Control
{
    readonly string icon;
    bool hover, keys;
    public ActionRow(string icon, string text)
    {
        this.icon = icon;
        Text = text;
        AccessibleRole = AccessibleRole.PushButton;
        AccessibleName = text;
        TabStop = true;
        SetStyle(Row.Styles, true);
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); }
    protected override void OnMouseDown(MouseEventArgs e) { keys = false; Focus(); }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter) OnClick(EventArgs.Empty);
        base.OnKeyDown(e);
    }
    protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Tab) keys = true; Invalidate(); base.OnKeyUp(e); }
    protected override void OnLostFocus(EventArgs e) { keys = false; Invalidate(); base.OnLostFocus(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Row.Draw(e.Graphics, this, icon, hover, Width);
        if (Focused && keys) Row.Focus(e.Graphics, this);
    }
}

class Slider : Control
{
    readonly string icon, unit;
    readonly int min, max;
    readonly Tween grow;
    int value;
    bool keys, drag;
    public event EventHandler Changed;
    public int Value
    {
        get { return value; }
        set
        {
            int v = Math.Max(min, Math.Min(max, value));
            if (v == this.value) return;
            this.value = v;
            Invalidate();
            if (Changed != null) Changed(this, EventArgs.Empty);
        }
    }
    public Slider(string icon, string text, string unit, int min, int max, int value)
    {
        this.icon = icon; this.unit = unit; this.min = min; this.max = max; this.value = value;
        Text = text;
        AccessibleName = text;
        AccessibleRole = AccessibleRole.Slider;
        TabStop = true;
        grow = new Tween(0, 120, delegate { Invalidate(); });
        SetStyle(Row.Styles, true);
    }
    int Knob { get { return Ui.S(20); } }
    int Start { get { return Ui.S(138); } }
    int Span { get { return Math.Max(Ui.S(40), Width - Start - Ui.S(58)); } }
    void Set(int x) { Value = min + (int)Math.Round((double)(x - Start - Knob / 2) / (Span - Knob) * (max - min)); }
    protected override void OnMouseDown(MouseEventArgs e)
    {
        keys = false; Focus();
        drag = e.Button == MouseButtons.Left && e.X >= Start - Ui.S(6);
        if (drag) Set(e.X);
    }
    protected override void OnMouseMove(MouseEventArgs e) { if (drag) Set(e.X); }
    protected override void OnMouseUp(MouseEventArgs e) { drag = false; }
    protected override void OnMouseEnter(EventArgs e) { grow.To(1); }
    protected override void OnMouseLeave(EventArgs e) { grow.To(0); }
    protected override bool IsInputKey(Keys k) { return k == Keys.Left || k == Keys.Right || k == Keys.Up || k == Keys.Down || base.IsInputKey(k); }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Left || e.KeyCode == Keys.Down) Value--;
        else if (e.KeyCode == Keys.Right || e.KeyCode == Keys.Up) Value++;
        base.OnKeyDown(e);
    }
    protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Tab) keys = true; Invalidate(); base.OnKeyUp(e); }
    protected override void OnLostFocus(EventArgs e) { keys = false; Invalidate(); base.OnLostFocus(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        Row.Draw(g, this, icon, false, Start);
        float t = Ui.S(4), y = Height / 2f, k = Knob, x = Start + (float)(value - min) / (max - min) * (Span - k);
        Ui.Fill(g, Ui.Track, Start, y - t / 2, Span, t, t / 2);
        Ui.Fill(g, Ui.Solid, Start, y - t / 2, x - Start + k / 2, t, t / 2);
        float d = k * (0.5f + 0.12f * grow.Value);
        Ui.Fill(g, Ui.Border, x, y - k / 2, k, k, k / 2);
        Ui.Fill(g, Ui.Hover, x + 1, y - k / 2 + 1, k - 2, k - 2, k / 2);
        Ui.Fill(g, Ui.Solid, x + k / 2 - d / 2, y - d / 2, d, d, d / 2);
        Ui.Write(g, value + unit, Row.Label, Ui.Muted, new Rectangle(Width - Ui.S(56), 0, Ui.S(42), Height), TextFormatFlags.Right);
        if (Focused && keys) Row.Focus(g, this);
    }
}

// A rounded card holding rows.
class Group : Panel
{
    public const int RowHeight = 44;
    public Group(params Control[] rows)
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        Controls.AddRange(rows);
        for (int i = 0; i < rows.Length; i++) rows[i].TabIndex = i;
    }
    static readonly Font heading = Ui.Font(12, true);
    public string Title;
    int Head { get { return Title == null ? 0 : Ui.S(30); } }
    public int Needed { get { return Ui.S(RowHeight) * Controls.Count + Ui.S(8) + Head; } }
    public void Replace(List<Control> rows)
    {
        SuspendLayout();
        while (Controls.Count > 0) Controls[0].Dispose();
        Controls.AddRange(rows.ToArray());
        for (int i = 0; i < rows.Count; i++) rows[i].TabIndex = i;
        ResumeLayout(true);
        Invalidate();
    }
    protected override void OnLayout(LayoutEventArgs e)
    {
        for (int i = 0; i < Controls.Count; i++)
            Controls[i].SetBounds(Ui.S(4), Head + Ui.S(4) + i * Ui.S(RowHeight), Math.Max(1, Width - Ui.S(8)), Ui.S(RowHeight));
    }
    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.Clear(Ui.Back);
        Ui.Smooth(e.Graphics);
        Ui.Panel(e.Graphics, Width, Height, Ui.S(12));
        if (Title != null) Ui.Write(e.Graphics, Title, heading, Ui.Muted, new Rectangle(Ui.S(16), Ui.S(8), Width - Ui.S(32), Ui.S(24)), TextFormatFlags.Left);
    }
}

class Note : Control
{
    public Note(string text, float px, bool strong, bool quiet)
    {
        Text = text;
        Font = Ui.Font(px, strong);
        ForeColor = quiet ? Ui.Muted : Ui.Text;
        BackColor = Ui.Back;
        TabStop = false;
        AccessibleRole = AccessibleRole.StaticText;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
    }
    const TextFormatFlags Flags = TextFormatFlags.WordBreak | TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix;
    public int NeededFor(int width) { return TextRenderer.MeasureText(Text, Font, new Size(width, 10000), Flags).Height + Ui.S(4); }
    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.Clear(BackColor);
        TextRenderer.DrawText(e.Graphics, Text, Font, ClientRectangle, ForeColor, Flags);
    }
}

// A row that only gives information.
class InfoRow : Control
{
    readonly string icon, value;
    public InfoRow(string icon, string text, string value)
    {
        this.icon = icon; this.value = value;
        Text = text;
        AccessibleName = value == "" ? text : text + ": " + value;
        AccessibleRole = AccessibleRole.StaticText;
        TabStop = false;
        SetStyle(Row.Styles, true);
        SetStyle(ControlStyles.Selectable, false);
    }
    protected override void OnPaint(PaintEventArgs e)
    {
        int need = value == "" ? 0 : TextRenderer.MeasureText(e.Graphics, value, Row.Label, Size.Empty, TextFormatFlags.NoPadding).Width;
        int right = Width - Ui.S(14), x = value == "" ? right : Math.Max(right - need - Ui.S(2), Ui.S(150));
        Row.Draw(e.Graphics, this, icon, false, x);
        if (value != "") Ui.Write(e.Graphics, value, Row.Label, Ui.Muted, new Rectangle(x, 0, right - x, Height), TextFormatFlags.Right);
    }
}

// Top card on the About page, with the same teal glow as the team app's home card.
class Hero : Control
{
    readonly Font big = Ui.Font(24, true), small = Ui.Font(14, false);
    public Hero()
    {
        AccessibleName = "TQ Shelf, version " + About.Version;
        TabStop = false;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
    }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Ui.Back);
        Ui.Smooth(g);
        Ui.Panel(g, Width, Height, Ui.S(16));
        using (GraphicsPath p = Ui.Round(1, 1, Width - 2, Height - 2, Ui.S(16) - 1))
        using (LinearGradientBrush b = new LinearGradientBrush(new Rectangle(0, -1, Width + 1, Height + 2), Color.FromArgb(0, 0x0F, 0x76, 0x6E), Color.FromArgb(200, 0x0F, 0x76, 0x6E), 20f))
        {
            Blend k = new Blend();
            k.Positions = new float[] { 0, 0.45f, 1 };
            k.Factors = new float[] { 0, 0.08f, 1 };
            b.Blend = k;
            g.FillPath(b, p);
        }
        int s = Ui.S(72), x = Ui.S(20) + s + Ui.S(18), w = Math.Max(1, Width - x - Ui.S(12)), y = Height / 2;
        Ui.Logo(g, Ui.S(20), (Height - s) / 2f, s);
        Ui.Write(g, "TQ Shelf", big, Ui.Text, new Rectangle(x, y - Ui.S(40), w, Ui.S(34)), TextFormatFlags.Left);
        Ui.Write(g, "Version " + About.Version, small, Ui.Accent, new Rectangle(x, y - Ui.S(4), w, Ui.S(20)), TextFormatFlags.Left);
        Ui.Write(g, "By TQ Marketing", small, Ui.Muted, new Rectangle(x, y + Ui.S(18), w, Ui.S(20)), TextFormatFlags.Left);
    }
}

class Pill : Button
{
    readonly bool main;
    bool hover;
    public Pill(string text, bool main, DialogResult result)
    {
        this.main = main;
        Text = text;
        DialogResult = result;
        Font = Ui.Font(14, main);
        Size = new Size(TextRenderer.MeasureText(text, Font).Width + Ui.S(36), Ui.S(36));
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Ui.Back);
        Ui.Smooth(g);
        Color c = main ? Ui.Solid : Ui.Hover;
        Ui.Fill(g, hover ? Ui.Mix(c, Color.White, 0.12f) : c, 0, 0, Width, Height, Ui.S(10));
        Ui.Write(g, Text, Font, main ? Ui.OnAccent : Ui.Text, ClientRectangle, TextFormatFlags.HorizontalCenter);
        if (Focused && ShowFocusCues) using (GraphicsPath p = Ui.Round(Ui.S(3), Ui.S(3), Width - Ui.S(6), Height - Ui.S(6), Ui.S(7))) using (Pen n = new Pen(main ? Ui.OnAccent : Ui.Text, Ui.Scale)) g.DrawPath(n, p);
    }
}

// Small message window in the app's own style. Pass no "no" text for a plain message.
class Ask : Form
{
    Ask(string title, string text, string yes, string no, Icon icon)
    {
        Text = title;
        if (icon != null) Icon = icon;
        AutoScaleMode = AutoScaleMode.None;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = false;
        ShowInTaskbar = icon == null;
        StartPosition = icon == null ? FormStartPosition.CenterScreen : FormStartPosition.CenterParent;
        BackColor = Ui.Back;
        int m = Ui.S(22), w = Ui.S(380);
        Note head = new Note(title, 18, true, false), body = new Note(text, 14, false, true);
        head.SetBounds(m, m, w - 2 * m, head.NeededFor(w - 2 * m));
        body.SetBounds(m, head.Bottom + Ui.S(6), w - 2 * m, body.NeededFor(w - 2 * m));
        Pill ok = new Pill(yes, true, DialogResult.OK);
        ok.Location = new Point(w - m - ok.Width, body.Bottom + Ui.S(22));
        Controls.AddRange(new Control[] { head, body, ok });
        AcceptButton = CancelButton = ok;
        if (no != null)
        {
            Pill cancel = new Pill(no, false, DialogResult.Cancel);
            cancel.Location = new Point(ok.Left - cancel.Width - Ui.S(8), ok.Top);
            Controls.Add(cancel);
            CancelButton = cancel;
        }
        ClientSize = new Size(w, ok.Bottom + m);
    }
    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        Native.Dwm(Handle, 20, 1);
        Native.Dwm(Handle, 35, ColorTranslator.ToWin32(Ui.Back));
    }
    public static bool Show(Form owner, string title, string text, string yes, string no)
    {
        using (Ask a = new Ask(title, text, yes, no, owner == null ? null : owner.Icon))
            return (owner == null ? a.ShowDialog() : a.ShowDialog(owner)) == DialogResult.OK;
    }
}

// Looks for a newer version on GitHub, downloads it, checks it and swaps it in.
// GitHub Actions builds the file (see .github/workflows/build.yml in the project).
static class Updates
{
    const string Base = "https://github.com/samrob919/tqshelf/releases/latest/download/";
    public static string Status = "Check for updates";
    public static Action<bool> Changed;      // true: a new version was just found by the automatic check
    static string version, file, hash, announced;
    static int busy;
    static string Exe { get { return Application.ExecutablePath; } }
    static readonly System.Threading.Timer timer = new System.Threading.Timer(delegate { if (version == null) Check(true); });

    public static void Start()
    {
        ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;   // TLS 1.2, which GitHub needs
        foreach (string x in new string[] { ".old", ".new" }) try { File.Delete(Exe + x); } catch (Exception) { }
        timer.Change(20000, 6 * 60 * 60 * 1000);
    }
    // What the button does: installs an update if there is one, otherwise looks for one.
    public static void Run()
    {
        ThreadPool.QueueUserWorkItem(delegate { if (version != null) Install(); else Check(false); });
    }
    static void Say(string text) { Status = text; if (Changed != null) Changed(false); }

    // One line per app: name|version|file|sha256
    public static string[] Find(string list)
    {
        foreach (string line in list.Split('\n'))
        {
            string[] p = line.Trim().Split('|');
            if (p.Length == 4 && p[0] == "tqshelf") return p;
        }
        return null;
    }
    static void Check(bool quiet)
    {
        if (Interlocked.Exchange(ref busy, 1) == 1) return;
        try
        {
            if (!quiet) Say("Checking...");
            string[] p;
            using (WebClient c = new WebClient()) p = Find(c.DownloadString(Base + "versions.txt"));
            if (p == null) throw new InvalidDataException();
            if (new Version(p[1]) > new Version(About.Version))
            {
                version = p[1]; file = p[2]; hash = p[3];
                Say("Update to version " + version);
                if (quiet && announced != version) { announced = version; if (Changed != null) Changed(true); }
            }
            else if (!quiet) Say("You're up to date");
        }
        catch (Exception) { if (!quiet) Say("Couldn't check. Try again"); }
        finally { busy = 0; }
    }
    static void Install()
    {
        if (Interlocked.Exchange(ref busy, 1) == 1) return;
        string fresh = Exe + ".new", old = Exe + ".old";
        try
        {
            Say("Downloading version " + version + "...");
            using (WebClient c = new WebClient()) c.DownloadFile(Base + file, fresh);
            string actual;
            using (System.Security.Cryptography.SHA256 sha = System.Security.Cryptography.SHA256.Create())
            using (FileStream f = File.OpenRead(fresh)) actual = BitConverter.ToString(sha.ComputeHash(f)).Replace("-", "");
            if (!actual.Equals(hash, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
            // Windows lets a running program be renamed, though not overwritten.
            File.Delete(old);
            File.Move(Exe, old);
            try { File.Move(fresh, Exe); } catch (Exception) { File.Move(old, Exe); throw; }
            Say("Restarting...");
            ProcessStartInfo p = new ProcessStartInfo("cmd.exe", "/c ping -n 4 127.0.0.1 >nul & start \"\" \"" + Exe + "\" /setup");
            p.CreateNoWindow = true;
            p.UseShellExecute = false;
            Process.Start(p);
            using (EventWaitHandle quit = new EventWaitHandle(false, EventResetMode.AutoReset, "TQShelf_Quit")) quit.Set();
        }
        catch (Exception)
        {
            try { File.Delete(fresh); } catch (Exception) { }
            Say("Update failed. Try again");
        }
        finally { busy = 0; }
    }
}

static class About
{
    public const string Version = "1.0.0", Website = "https://tq-marketing.co.uk";
    public const string Licences =
        "TQ Shelf\r\n(c) 2027 TQ Marketing\r\n\r\n" +
        "It includes these open-source parts:\r\n\r\n" +
        "DM Sans (font)\r\nCopyright 2014 The DM Sans Project Authors (https://github.com/googlefonts/dm-fonts)\r\nSIL Open Font License, Version 1.1: https://openfontlicense.org\r\n\r\n" +
        "Fluent UI System Icons\r\nMIT License\r\nCopyright (c) 2020 Microsoft Corporation\r\n\r\n" +
        "Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the \"Software\"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:\r\n\r\n" +
        "The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.\r\n\r\n" +
        "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.\r\n";
}

class LicenceForm : Form
{
    readonly TextBox box = new TextBox();
    public LicenceForm()
    {
        Text = "Licences";
        AutoScaleMode = AutoScaleMode.None;
        StartPosition = FormStartPosition.CenterParent;
        MaximizeBox = MinimizeBox = false;
        ShowInTaskbar = false;
        KeyPreview = true;
        BackColor = Ui.Back;
        ClientSize = new Size(Ui.S(520), Ui.S(440));
        Padding = new Padding(Ui.S(18), Ui.S(8), Ui.S(8), Ui.S(18));
        box.Multiline = true;
        box.ReadOnly = true;
        box.ScrollBars = ScrollBars.Vertical;
        box.BorderStyle = BorderStyle.None;
        box.BackColor = Ui.Back;
        box.ForeColor = Ui.Muted;
        box.Font = Ui.Font(13, false);
        box.Dock = DockStyle.Fill;
        box.Text = About.Licences;
        box.Select(0, 0);
        Controls.Add(box);
    }
    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        Native.Dwm(Handle, 20, 1);
        Native.Dwm(Handle, 35, ColorTranslator.ToWin32(Ui.Back));
        Native.Theme(box.Handle, "DarkMode_Explorer");
    }
    protected override void OnKeyDown(KeyEventArgs e) { if (e.KeyCode == Keys.Escape) Close(); base.OnKeyDown(e); }
}

// One button in the side menu.
class NavItem : Control
{
    static readonly Font normal = Ui.Font(14, false), strong = Ui.Font(14, true);
    readonly string icon;
    bool hover, keys, selected;
    public bool Compact;
    public bool Selected { get { return selected; } set { selected = value; AccessibleDescription = value ? "Current page" : ""; Invalidate(); } }
    public NavItem(string icon, string text)
    {
        this.icon = icon;
        Text = text;
        AccessibleName = text;
        AccessibleRole = AccessibleRole.PushButton;
        TabStop = true;
        SetStyle(Row.Styles, true);
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); }
    protected override void OnMouseDown(MouseEventArgs e) { keys = false; Focus(); }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter) OnClick(EventArgs.Empty);
        base.OnKeyDown(e);
    }
    protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Tab) keys = true; Invalidate(); base.OnKeyUp(e); }
    protected override void OnLostFocus(EventArgs e) { keys = false; Invalidate(); base.OnLostFocus(e); }
    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Ui.Back);
        Ui.Smooth(g);
        if (selected) Ui.Fill(g, Ui.Mix(Ui.Back, Ui.Accent, 0.16f), 0, 0, Width, Height, Ui.S(10));
        else if (hover) Ui.Fill(g, Ui.Card, 0, 0, Width, Height, Ui.S(10));
        Color c = selected ? Ui.Accent : Ui.Muted;
        Icons.Draw(g, icon, c, Compact ? Width / 2f : Ui.S(22), Height / 2f, Ui.S(20));
        if (!Compact) Ui.Write(g, Text, selected ? strong : normal, selected ? Ui.Accent : Ui.Text, new Rectangle(Ui.S(44), 0, Width - Ui.S(48), Height), TextFormatFlags.Left);
        if (Focused && keys) Row.Focus(g, this);
    }
}

// One page: a heading, then its cards from top to bottom. Scrolls when it doesn't fit.
class PageView : Panel
{
    public readonly NavItem Button;
    readonly Control[] items;
    public PageView(string icon, string title, params Control[] content)
    {
        Button = new NavItem(icon, title);
        Note head = new Note(title, 24, true, false);
        items = new Control[content.Length + 1];
        items[0] = head;
        content.CopyTo(items, 1);
        DoubleBuffered = true;
        AutoScroll = true;
        BackColor = Ui.Back;
        Visible = false;
        Controls.AddRange(items);
        for (int i = 0; i < items.Length; i++) items[i].TabIndex = i;
    }
    protected override void OnHandleCreated(EventArgs e) { base.OnHandleCreated(e); Native.Theme(Handle, "DarkMode_Explorer"); }
    protected override void OnResize(EventArgs e) { base.OnResize(e); Arrange(); }
    static int HeightOf(Control c, int w)
    {
        Group g = c as Group;
        if (g != null) return g.Needed;
        Note n = c as Note;
        if (n != null) return n.NeededFor(w);
        return c is Hero ? Ui.S(124) : 0;   // 0: takes the spare space
    }
    public void Arrange()
    {
        if (items == null || ClientSize.Width < Ui.S(60)) return;
        int m = Ui.S(20), gap = Ui.S(10), w = Math.Min(ClientSize.Width - 2 * m, Ui.S(720)), rest = 2 * m - gap;
        foreach (Control c in items) rest += HeightOf(c, w) + gap;
        int spare = Math.Max(Ui.S(170), Math.Min(Ui.S(340), ClientSize.Height - rest));
        SuspendLayout();
        Point o = AutoScrollPosition;
        int y = m;
        foreach (Control c in items)
        {
            int h = HeightOf(c, w);
            if (h == 0) h = spare;
            c.SetBounds(m + o.X, y + o.Y, w, h);
            y += h + gap;
        }
        AutoScrollMinSize = new Size(0, y - gap + m);
        ResumeLayout();
    }
}

// The floating shelf: drop things in, drag them out, right-click for more.
class ShelfForm : Form
{
    const int Cols = 3, TileW = 100, TileH = 112, Gap = 4, Pad = 12, Head = 46, Foot = 30, Thumb = 64, MaxRows = 3;
    static readonly Font title = Ui.Font(15, true), small = Ui.Font(12, false), name = Ui.Font(12, false), big = Ui.Font(15, true);
    readonly System.Windows.Forms.Timer hideLater = new System.Windows.Forms.Timer();
    readonly Tween fade;
    int hoverTile = -1, hoverButton = -1, pressTile = -1, scroll;
    Point pressAt;
    bool over, dragging, pressedButton;
    public string Status;
    public bool OpenedByShake;

    enum Btn { Close, Clear, Convert }

    public ShelfForm()
    {
        Text = "TQ Shelf";
        AccessibleName = "TQ Shelf";
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        KeyPreview = true;
        AllowDrop = true;
        AutoScaleMode = AutoScaleMode.None;
        BackColor = Ui.Back;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        hideLater.Interval = 1500;
        hideLater.Tick += delegate { hideLater.Stop(); if (Shelf.All.Count == 0 && !Bounds.Contains(Cursor.Position)) Hide(); };
        fade = new Tween(0, 140, delegate(float t) { Opacity = Math.Max(0.01, t); });
        Fit();
    }
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams p = base.CreateParams;
            p.ExStyle |= 0x80;                       // no Alt+Tab entry
            p.ClassStyle |= 0x20000;                 // drop shadow
            return p;
        }
    }
    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        Native.Dwm(Handle, 33, 2);                                   // round corners (Windows 11)
        Native.Dwm(Handle, 34, ColorTranslator.ToWin32(Ui.Border));  // border colour
        Native.Dwm(Handle, 20, 1);
    }

    int Rows { get { return Math.Max(1, (Shelf.All.Count + Cols - 1) / Cols); } }
    int Body { get { return Shelf.All.Count == 0 ? Ui.S(150) : Math.Min(Rows, MaxRows) * Ui.S(TileH) + (Math.Min(Rows, MaxRows) - 1) * Ui.S(Gap); }
    }
    int Content { get { return Rows * Ui.S(TileH) + (Rows - 1) * Ui.S(Gap); } }
    int MaxScroll { get { return Math.Max(0, Content - Body); } }

    public void Fit()
    {
        int w = 2 * Ui.S(Pad) + Cols * Ui.S(TileW) + (Cols - 1) * Ui.S(Gap);
        int h = Ui.S(Head) + Body + (Shelf.All.Count > 0 ? Ui.S(Foot) : Ui.S(Pad));
        Size old = Size;
        ClientSize = new Size(w, h);
        scroll = Math.Max(0, Math.Min(scroll, MaxScroll));
        if (Visible && old.Height != Height)
        {
            Rectangle a = Screen.FromRectangle(Bounds).WorkingArea;
            if (Bottom > a.Bottom) Top = Math.Max(a.Top, a.Bottom - Height);
        }
        Invalidate();
    }
    public void Refresh2() { Shelf.Tidy(); Fit(); if (Shelf.All.Count > 0) hideLater.Stop(); }

    // Appears beside the pointer without taking the keyboard from what you're doing.
    public void ShowAt(Point p, bool byShake)
    {
        hideLater.Stop();
        OpenedByShake = byShake;
        Shelf.Tidy();
        Fit();
        if (!Visible)
        {
            Rectangle a = Screen.FromPoint(p).WorkingArea;
            int x = p.X + Ui.S(28), y = p.Y - Height / 2;
            if (x + Width > a.Right) x = p.X - Ui.S(28) - Width;
            Location = new Point(Math.Max(a.Left, Math.Min(x, a.Right - Width)), Math.Max(a.Top, Math.Min(y, a.Bottom - Height)));
            fade.Jump(0);
            Opacity = 0.01;
            Show();
            fade.To(1);
        }
        BringToFront();
    }
    // Called when the mouse button is let go somewhere: an empty shelf that was shaken open goes away by itself.
    public void Released(Point p)
    {
        if (Visible && OpenedByShake && Shelf.All.Count == 0 && !Bounds.Contains(p)) hideLater.Start();
    }

    Rectangle BodyRect { get { return new Rectangle(Ui.S(Pad), Ui.S(Head), ClientSize.Width - 2 * Ui.S(Pad), Body); } }
    Rectangle TileRect(int i)
    {
        int c = i % Cols, r = i / Cols;
        return new Rectangle(Ui.S(Pad) + c * (Ui.S(TileW) + Ui.S(Gap)), Ui.S(Head) + r * (Ui.S(TileH) + Ui.S(Gap)) - scroll, Ui.S(TileW), Ui.S(TileH));
    }
    int TileAt(Point p)
    {
        if (!BodyRect.Contains(p)) return -1;
        for (int i = 0; i < Shelf.All.Count; i++) if (TileRect(i).Contains(p)) return i;
        return -1;
    }
    List<Btn> Buttons()
    {
        List<Btn> b = new List<Btn> { Btn.Close };
        if (Shelf.All.Count > 0) { b.Add(Btn.Clear); b.Add(Btn.Convert); }
        return b;
    }
    Rectangle ButtonRect(int n) { int s = Ui.S(32); return new Rectangle(ClientSize.Width - Ui.S(Pad) + Ui.S(4) - (n + 1) * (s + Ui.S(2)), (Ui.S(Head) - s) / 2, s, s); }
    int ButtonAt(Point p) { List<Btn> b = Buttons(); for (int i = 0; i < b.Count; i++) if (ButtonRect(i).Contains(p)) return i; return -1; }

    List<ShelfItem> Chosen
    {
        get
        {
            List<ShelfItem> s = Shelf.All.FindAll(delegate(ShelfItem i) { return i.Selected; });
            return s.Count > 0 ? s : new List<ShelfItem>(Shelf.All);
        }
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Ui.Back);
        Ui.Smooth(g);
        int n = Shelf.All.Count;
        Ui.Logo(g, Ui.S(Pad), (Ui.S(Head) - Ui.S(24)) / 2f, Ui.S(24));
        Ui.Write(g, "Shelf", title, Ui.Text, new Rectangle(Ui.S(Pad + 32), 0, Ui.S(60), Ui.S(Head)), TextFormatFlags.Left);
        if (n > 0) Ui.Write(g, n == 1 ? "1 item" : n + " items", small, Ui.Muted, new Rectangle(Ui.S(Pad + 84), 0, Ui.S(70), Ui.S(Head)), TextFormatFlags.Left);
        List<Btn> buttons = Buttons();
        for (int i = 0; i < buttons.Count; i++)
        {
            Rectangle r = ButtonRect(i);
            if (i == hoverButton) Ui.Fill(g, Ui.Hover, r.X, r.Y, r.Width, r.Height, Ui.S(8));
            string icon = buttons[i] == Btn.Close ? Icons.Close : buttons[i] == Btn.Clear ? Icons.Remove : Icons.Swap;
            Icons.Draw(g, icon, i == hoverButton ? Ui.Text : Ui.Muted, r.X + r.Width / 2f, r.Y + r.Height / 2f, Ui.S(18));
        }

        Rectangle body = BodyRect;
        if (n == 0)
        {
            using (GraphicsPath p = Ui.Round(body.X + 1, body.Y + 1, body.Width - 2, body.Height - 2, Ui.S(12)))
            using (Pen pen = new Pen(over ? Ui.Accent : Ui.Track, Ui.Scale * (over ? 2 : 1.2f)))
            {
                if (!over) pen.DashPattern = new float[] { 4, 3 };
                g.DrawPath(pen, p);
            }
            Icons.Draw(g, Icons.Add, over ? Ui.Accent : Ui.Muted, body.X + body.Width / 2f, body.Y + Ui.S(46), Ui.S(28));
            Ui.Write(g, over ? "Let go to add it" : "Drop things here", big, Ui.Text, new Rectangle(body.X, body.Y + Ui.S(72), body.Width, Ui.S(24)), TextFormatFlags.HorizontalCenter);
            Ui.Write(g, "Files, pictures, text or links", small, Ui.Muted, new Rectangle(body.X, body.Y + Ui.S(98), body.Width, Ui.S(20)), TextFormatFlags.HorizontalCenter);
            return;
        }

        GraphicsState st = g.Save();
        g.SetClip(body);
        for (int i = 0; i < n; i++)
        {
            Rectangle r = TileRect(i);
            if (r.Bottom < body.Top || r.Top > body.Bottom) continue;
            ShelfItem it = Shelf.All[i];
            if (it.Selected) Ui.Fill(g, Ui.Mix(Ui.Back, Ui.Accent, 0.16f), r.X, r.Y, r.Width, r.Height, Ui.S(10));
            else if (i == hoverTile) Ui.Fill(g, Ui.Card, r.X, r.Y, r.Width, r.Height, Ui.S(10));
            if (it.Thumb == null) Ask4Thumb(it);
            int t = Ui.S(Thumb);
            Rectangle box = new Rectangle(r.X + (r.Width - t) / 2, r.Y + Ui.S(8), t, t);
            if (it.Text != null && it.Ext == ".txt") DrawText(g, it, box);
            else if (it.Thumb != null && it.Thumb.Width > 1)
            {
                double k = Math.Min((double)t / it.Thumb.Width, (double)t / it.Thumb.Height);
                int w = (int)(it.Thumb.Width * k), h = (int)(it.Thumb.Height * k);
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.DrawImage(it.Thumb, box.X + (t - w) / 2, box.Y + (t - h) / 2, w, h);
            }
            if (it.Busy)
            {
                Ui.Fill(g, Color.FromArgb(200, Ui.Back), box.X, box.Y, box.Width, box.Height, Ui.S(8));
                Icons.Draw(g, Icons.Reset, Ui.Accent, box.X + t / 2f, box.Y + t / 2f, Ui.S(22));
            }
            Rectangle tr = new Rectangle(r.X + Ui.S(4), box.Bottom + Ui.S(4), r.Width - Ui.S(8), r.Bottom - box.Bottom - Ui.S(8));
            TextRenderer.DrawText(g, it.Name, name, tr, it.Selected ? Ui.Text : Ui.Mix(Ui.Muted, Ui.Text, 0.5f),
                TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl | TextFormatFlags.EndEllipsis | TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
        }
        g.Restore(st);
        if (over) using (GraphicsPath p = Ui.Round(body.X, body.Y, body.Width - 1, body.Height - 1, Ui.S(10))) using (Pen pen = new Pen(Ui.Accent, Ui.Scale * 2)) g.DrawPath(pen, p);
        if (MaxScroll > 0)
        {
            float track = body.Height, bar = Math.Max(Ui.S(24), track * body.Height / Content), y = body.Y + (track - bar) * scroll / MaxScroll;
            Ui.Fill(g, Ui.Track, ClientSize.Width - Ui.S(6), y, Ui.S(3), bar, Ui.S(2));
        }
        string foot = Status ?? "Drag out to use  \u00B7  Right-click for more";
        Ui.Write(g, foot, small, Status != null ? Ui.Accent : Ui.Muted, new Rectangle(Ui.S(Pad), ClientSize.Height - Ui.S(Foot), ClientSize.Width - 2 * Ui.S(Pad), Ui.S(Foot) - Ui.S(6)), TextFormatFlags.HorizontalCenter);
    }
    // Pictures of files are made in the background, so a big video can't hold up the shelf.
    void Ask4Thumb(ShelfItem it)
    {
        if (it.Asked) return;
        it.Asked = true;
        string path = it.Path;
        int size = Ui.S(Thumb) * 2;
        ThreadPool.QueueUserWorkItem(delegate
        {
            Bitmap b = null;
            try { b = Thumbs.Make(path, size); } catch (Exception) { }
            try { BeginInvoke((Action)delegate { it.Thumb = b ?? new Bitmap(1, 1); Invalidate(); }); } catch (Exception) { }
        });
    }
    // Text and notes show their first words, like a sticky note.
    static void DrawText(Graphics g, ShelfItem it, Rectangle box)
    {
        Ui.Fill(g, Ui.Card, box.X, box.Y, box.Width, box.Height, Ui.S(8));
        using (GraphicsPath p = Ui.Round(box.X, box.Y, box.Width - 1, box.Height - 1, Ui.S(8))) using (Pen pen = new Pen(Ui.Border, Ui.Scale)) g.DrawPath(pen, p);
        Rectangle r = Rectangle.Inflate(box, -Ui.S(6), -Ui.S(6));
        using (Font f = Ui.Font(9, false))
            TextRenderer.DrawText(g, it.Text, f, r, Ui.Muted, TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
    }

    // ----- mouse -----
    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (pressTile >= 0 && e.Button == MouseButtons.Left && !dragging)
        {
            Size d = SystemInformation.DragSize;
            if (Math.Abs(e.X - pressAt.X) > d.Width || Math.Abs(e.Y - pressAt.Y) > d.Height) { DragOut(pressTile); return; }
        }
        int t = TileAt(e.Location), b = ButtonAt(e.Location);
        if (t != hoverTile || b != hoverButton) { hoverTile = t; hoverButton = b; Invalidate(); }
        Cursor = b >= 0 ? Cursors.Hand : Cursors.Default;
    }
    protected override void OnMouseLeave(EventArgs e) { hoverTile = hoverButton = -1; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e)
    {
        base.OnMouseDown(e);
        Activate();
        pressedButton = false;
        int b = ButtonAt(e.Location);
        if (b >= 0) { pressedButton = true; return; }
        int t = TileAt(e.Location);
        pressTile = t; pressAt = e.Location;
        if (t < 0)
        {
            if (e.Button == MouseButtons.Left && e.Y < Ui.S(Head))
            {
                Native.ReleaseCapture();
                Native.SendMessage(Handle, 0xA1, (IntPtr)2, IntPtr.Zero);   // move the shelf by its top bar
            }
            else if (e.Button == MouseButtons.Left) { foreach (ShelfItem i in Shelf.All) i.Selected = false; Invalidate(); }
            return;
        }
        ShelfItem it = Shelf.All[t];
        if ((ModifierKeys & Keys.Control) != 0 && e.Button == MouseButtons.Left) it.Selected = !it.Selected;
        else if (!it.Selected) { foreach (ShelfItem i in Shelf.All) i.Selected = false; it.Selected = true; }
        Invalidate();
    }
    protected override void OnMouseUp(MouseEventArgs e)
    {
        base.OnMouseUp(e);
        int b = ButtonAt(e.Location);
        if (pressedButton && b >= 0 && e.Button == MouseButtons.Left) { Press(Buttons()[b], ButtonRect(b)); pressedButton = false; return; }
        int t = TileAt(e.Location);
        if (e.Button == MouseButtons.Right)
        {
            if (t >= 0) Menu(Chosen, e.Location);
            pressTile = -1;
            return;
        }
        if (t >= 0 && t == pressTile && (ModifierKeys & Keys.Control) == 0)
        {
            foreach (ShelfItem i in Shelf.All) i.Selected = false;
            Shelf.All[t].Selected = true;
            Invalidate();
        }
        pressTile = -1;
    }
    protected override void OnMouseDoubleClick(MouseEventArgs e)
    {
        base.OnMouseDoubleClick(e);
        int t = TileAt(e.Location);
        if (t >= 0) Open(Shelf.All[t]);
    }
    protected override void OnMouseWheel(MouseEventArgs e)
    {
        base.OnMouseWheel(e);
        scroll = Math.Max(0, Math.Min(MaxScroll, scroll - e.Delta / 120 * Ui.S(TileH / 2)));
        Invalidate();
    }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        base.OnKeyDown(e);
        if (e.KeyCode == Keys.Escape) Hide();
        else if (e.KeyCode == Keys.Delete) RemoveChosen();
        else if (e.Control && e.KeyCode == Keys.A) { foreach (ShelfItem i in Shelf.All) i.Selected = true; Invalidate(); }
        else if (e.Control && e.KeyCode == Keys.C) Copy(Chosen);
        else if (e.Control && e.KeyCode == Keys.V) Paste();
        else if (e.KeyCode == Keys.Enter) foreach (ShelfItem i in Chosen) Open(i);
    }

    void Press(Btn b, Rectangle r)
    {
        if (b == Btn.Close) Hide();
        else if (b == Btn.Clear) RemoveChosen();
        else Menu(Chosen, new Point(r.Left, r.Bottom));
    }
    void RemoveChosen()
    {
        List<ShelfItem> s = Shelf.All.FindAll(delegate(ShelfItem i) { return i.Selected; });
        Shelf.Remove(s.Count > 0 ? s : new List<ShelfItem>(Shelf.All));
        if (Shelf.All.Count == 0) Hide(); else Fit();
    }
    static void Open(ShelfItem i) { try { Process.Start(i.Path); } catch (Exception) { } }
    static void Reveal(ShelfItem i) { try { Process.Start("explorer.exe", "/select,\"" + i.Path + "\""); } catch (Exception) { } }

    DataObject Data(List<ShelfItem> items)
    {
        DataObject d = new DataObject();
        System.Collections.Specialized.StringCollection files = new System.Collections.Specialized.StringCollection();
        foreach (ShelfItem i in items) files.Add(i.Path);
        d.SetFileDropList(files);
        if (items.Count == 1 && items[0].Text != null) d.SetText(items[0].Text, TextDataFormat.UnicodeText);
        return d;
    }
    static void Copy(List<ShelfItem> items)
    {
        if (items.Count == 0) return;
        try
        {
            DataObject d = new DataObject();
            System.Collections.Specialized.StringCollection files = new System.Collections.Specialized.StringCollection();
            foreach (ShelfItem i in items) files.Add(i.Path);
            d.SetFileDropList(files);
            if (items.Count == 1 && items[0].Text != null) d.SetText(items[0].Text, TextDataFormat.UnicodeText);
            Clipboard.SetDataObject(d, true);
        }
        catch (Exception) { }
    }
    void Paste()
    {
        try { Take(Clipboard.GetDataObject()); } catch (Exception) { }
    }

    // Works like File Explorer: files move on the same drive and copy to another one.
    void DragOut(int tile)
    {
        if (tile < 0 || tile >= Shelf.All.Count) return;
        ShelfItem it = Shelf.All[tile];
        List<ShelfItem> items = it.Selected ? Shelf.All.FindAll(delegate(ShelfItem i) { return i.Selected; }) : new List<ShelfItem> { it };
        dragging = true;
        pressTile = -1;
        DragDropEffects done = DragDropEffects.None;
        try { done = DoDragDrop(Data(items), DragDropEffects.Copy | DragDropEffects.Move | DragDropEffects.Link); }
        catch (Exception) { }
        dragging = false;
        bool moved = Shelf.Tidy();
        if (done != DragDropEffects.None && Settings.RemoveAfter)
            Shelf.Remove(items.FindAll(delegate(ShelfItem i) { return Shelf.All.Contains(i); }));
        if ((moved || done != DragDropEffects.None) && Shelf.All.Count == 0) Hide();
        else Fit();
    }

    // ----- drop in -----
    static bool Wanted(IDataObject d)
    {
        return d != null && (d.GetDataPresent(DataFormats.FileDrop) || d.GetDataPresent(DataFormats.Bitmap) || d.GetDataPresent(DataFormats.UnicodeText) || d.GetDataPresent(DataFormats.Text));
    }
    protected override void OnDragEnter(DragEventArgs e)
    {
        base.OnDragEnter(e);
        if (dragging || !Wanted(e.Data)) { e.Effect = DragDropEffects.None; return; }
        e.Effect = (e.AllowedEffect & DragDropEffects.Copy) != 0 ? DragDropEffects.Copy : DragDropEffects.Link;
        hideLater.Stop();
        over = true; Invalidate();
    }
    protected override void OnDragOver(DragEventArgs e)
    {
        base.OnDragOver(e);
        if (dragging || !Wanted(e.Data)) { e.Effect = DragDropEffects.None; return; }
        e.Effect = (e.AllowedEffect & DragDropEffects.Copy) != 0 ? DragDropEffects.Copy : DragDropEffects.Link;
    }
    protected override void OnDragLeave(EventArgs e) { base.OnDragLeave(e); over = false; Invalidate(); }
    protected override void OnDragDrop(DragEventArgs e)
    {
        base.OnDragDrop(e);
        over = false;
        Take(e.Data);
    }
    void Take(IDataObject d)
    {
        if (d == null) return;
        int before = Shelf.All.Count;
        if (d.GetDataPresent(DataFormats.FileDrop))
        {
            string[] files = d.GetData(DataFormats.FileDrop) as string[];
            if (files != null) foreach (string f in files) Shelf.AddFile(f, false);
        }
        else if (d.GetDataPresent(DataFormats.Bitmap))
        {
            Image i = d.GetData(DataFormats.Bitmap) as Image;
            if (i != null) Shelf.AddPicture(i);
        }
        else
        {
            string t = d.GetData(DataFormats.UnicodeText) as string ?? d.GetData(DataFormats.Text) as string;
            Shelf.AddText(t);
        }
        if (Shelf.All.Count > before)
        {
            foreach (ShelfItem i in Shelf.All) i.Selected = false;
            scroll = MaxScrollAfterFit();
        }
        Fit();
        Activate();
    }
    int MaxScrollAfterFit() { return Math.Max(0, Content - Body); }

    // ----- right-click menu -----
    void Menu(List<ShelfItem> items, Point at)
    {
        if (items.Count == 0) return;
        FlyMenu m = new FlyMenu();
        ShelfItem one = items.Count == 1 ? items[0] : null;
        if (one != null)
        {
            m.Add("Open", Icons.Open, delegate { Open(one); });
            if (!one.Ours) m.Add("Show in folder", Icons.Folder, delegate { Reveal(one); });
        }
        m.Add(items.Count == 1 ? "Copy" : "Copy all " + items.Count, Icons.Tabs, delegate { Copy(items); });
        List<ShelfItem> pdf = items.FindAll(Converter.CanPdf), pics = items.FindAll(Converter.IsPicture);
        List<ShelfItem> notJpg = pics.FindAll(delegate(ShelfItem i) { return i.Ext != ".jpg" && i.Ext != ".jpeg"; });
        List<ShelfItem> notPng = pics.FindAll(delegate(ShelfItem i) { return i.Ext != ".png"; });
        if (pdf.Count > 0 || pics.Count > 0) m.Items.Add(new ToolStripSeparator());
        if (pdf.Count > 0) m.Add(pdf.Count == 1 ? "Save as PDF" : "Save each as PDF", Icons.File, delegate { Run(pdf, "PDF", Converter.ToPdf); });
        if (pics.Count > 1) m.Add("All pictures in one PDF", Icons.File, delegate { RunOnce(pics, "PDF", Converter.OnePdf); });
        if (notJpg.Count > 0) m.Add("Save as JPG", Icons.Screenshot, delegate { Run(notJpg, "JPG", Converter.ToJpg); });
        if (notPng.Count > 0) m.Add("Save as PNG", Icons.Screenshot, delegate { Run(notPng, "PNG", Converter.ToPng); });
        if (pics.Count > 0) m.Add("Make smaller for sending", Icons.Speed, delegate { Run(pics, "smaller picture", Converter.Smaller); });
        m.Add(items.Count == 1 ? "Zip it" : "Zip them together", Icons.Folder, delegate { RunOnce(items, "zip", Converter.Zip); });
        m.Items.Add(new ToolStripSeparator());
        m.Add(items.Count == 1 ? "Remove from shelf" : "Remove " + items.Count + " from shelf", Icons.Remove, delegate { Shelf.Remove(items); if (Shelf.All.Count == 0) Hide(); else Fit(); });
        m.Closed += delegate { BeginInvoke((Action)m.Dispose); };
        m.Show(this, at);
    }

    // Converting happens in the background; new files appear on the shelf as they're made.
    void Run(List<ShelfItem> items, string what, Func<ShelfItem, string> make)
    {
        Work(items, what, delegate(Action<int> step)
        {
            List<string> made = new List<string>();
            for (int n = 0; n < items.Count; n++) { step(n); made.Add(make(items[n])); }
            return made;
        });
    }
    void RunOnce(List<ShelfItem> items, string what, Func<List<ShelfItem>, string> make)
    {
        Work(items, what, delegate(Action<int> step) { step(-1); return new List<string> { make(items) }; });
    }
    void Work(List<ShelfItem> items, string what, Func<Action<int>, List<string>> job)
    {
        foreach (ShelfItem i in items) i.Busy = true;
        Status = "Making " + what + "...";
        Invalidate();
        Thread t = new Thread(delegate()
        {
            List<string> made = null;
            string error = null;
            try
            {
                made = job(delegate(int n)
                {
                    if (items.Count > 1 && n >= 0) BeginInvoke((Action)delegate { Status = "Making " + what + " " + (n + 1) + " of " + items.Count + "..."; Invalidate(); });
                });
            }
            catch (Exception x) { error = x.Message; }
            BeginInvoke((Action)delegate
            {
                foreach (ShelfItem i in items) i.Busy = false;
                Status = null;
                if (made != null)
                {
                    foreach (ShelfItem i in Shelf.All) i.Selected = false;
                    foreach (string f in made) { ShelfItem a = Shelf.AddFile(f, false); if (a != null) a.Selected = true; }
                    scroll = MaxScrollAfterFit();
                }
                Fit();
                if (error != null) Ask.Show(this, "Couldn't make the " + what, error, "OK", null);
            });
        });
        t.IsBackground = true;
        t.SetApartmentState(ApartmentState.STA);   // Office needs this
        t.Start();
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; Hide(); }
        base.OnFormClosing(e);
    }
}

static class Settings
{
    const string Key = @"Software\TQShelf";
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    public static bool Shake = true, DragOnly = true, Hotkey = true, RemoveAfter;
    public static int Sensitivity = 5, WindowW = 780, WindowH = 600;

    public static void Load()
    {
        using (RegistryKey k = Registry.CurrentUser.OpenSubKey(Key))
        {
            if (k == null) return;
            Shake = Read(k, "Shake", 1, 0, 1) == 1;
            DragOnly = Read(k, "DragOnly", 1, 0, 1) == 1;
            Hotkey = Read(k, "Hotkey", 1, 0, 1) == 1;
            RemoveAfter = Read(k, "RemoveAfter", 0, 0, 1) == 1;
            Sensitivity = Read(k, "Sensitivity", 5, 1, 10);
            WindowW = Read(k, "AppW", 780, 400, 4000);
            WindowH = Read(k, "AppH", 600, 420, 4000);
        }
    }
    static int Read(RegistryKey k, string name, int def, int min, int max)
    {
        object v = k.GetValue(name);
        return v is int ? Math.Max(min, Math.Min(max, (int)v)) : def;
    }
    public static void Save()
    {
        using (RegistryKey k = Registry.CurrentUser.CreateSubKey(Key))
        {
            k.SetValue("Shake", Shake ? 1 : 0);
            k.SetValue("DragOnly", DragOnly ? 1 : 0);
            k.SetValue("Hotkey", Hotkey ? 1 : 0);
            k.SetValue("RemoveAfter", RemoveAfter ? 1 : 0);
            k.SetValue("Sensitivity", Sensitivity);
            k.SetValue("AppW", WindowW);
            k.SetValue("AppH", WindowH);
        }
    }
    public static void Defaults() { Shake = true; DragOnly = true; Hotkey = true; RemoveAfter = false; Sensitivity = 5; }
    public static bool AutoStart
    {
        get { using (RegistryKey k = Registry.CurrentUser.OpenSubKey(RunKey)) return k != null && k.GetValue("TQShelf") != null; }
        set
        {
            using (RegistryKey k = Registry.CurrentUser.CreateSubKey(RunKey))
                if (value) k.SetValue("TQShelf", "\"" + Application.ExecutablePath + "\" /tray");
                else k.DeleteValue("TQShelf", false);
        }
    }
    public static void Forget()
    {
        AutoStart = false;
        Registry.CurrentUser.DeleteSubKeyTree(Key, false);
    }
}

// Start menu shortcut, "Send to > TQ Shelf" and the entry in Windows' Installed apps list.
static class Installer
{
    const string Entry = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\TQShelf";
    static string Shortcut { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), "TQ Shelf.lnk"); } }
    static string SendTo { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.SendTo), "TQ Shelf.lnk"); } }

    static void Link(string file, string args, string about)
    {
        try
        {
            Type t = Type.GetTypeFromProgID("WScript.Shell");
            object shell = Activator.CreateInstance(t);
            object link = t.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { file });
            Type lt = link.GetType();
            lt.InvokeMember("TargetPath", BindingFlags.SetProperty, null, link, new object[] { Application.ExecutablePath });
            lt.InvokeMember("Arguments", BindingFlags.SetProperty, null, link, new object[] { args });
            lt.InvokeMember("Description", BindingFlags.SetProperty, null, link, new object[] { about });
            lt.InvokeMember("Save", BindingFlags.InvokeMethod, null, link, null);
        }
        catch (Exception) { }
    }
    public static void Register(bool first)
    {
        string exe = Application.ExecutablePath;
        Link(Shortcut, "", "Shake the cursor to open a shelf for files");
        Link(SendTo, "/add", "Put these on the TQ Shelf");
        using (RegistryKey k = Registry.CurrentUser.CreateSubKey(Entry))
        {
            k.SetValue("DisplayName", "TQ Shelf");
            k.SetValue("DisplayVersion", About.Version);
            k.SetValue("DisplayIcon", exe);
            k.SetValue("Publisher", "TQ Marketing");
            k.SetValue("URLInfoAbout", About.Website);
            k.SetValue("InstallLocation", Path.GetDirectoryName(exe));
            k.SetValue("UninstallString", "\"" + exe + "\" /uninstall");
            k.SetValue("NoModify", 1);
            k.SetValue("NoRepair", 1);
        }
        if (first) Settings.AutoStart = true;          // on by default, like the other TQ apps
        else if (Settings.AutoStart) Settings.AutoStart = true;   // refresh the command line
    }
    public static void Remove()
    {
        if (!Ask.Show(null, "Uninstall TQ Shelf?", "This removes the app, its settings and anything still on the shelf that was saved there, like dropped text and pictures. Your own files stay where they are.", "Uninstall", "Cancel")) return;
        using (EventWaitHandle quit = new EventWaitHandle(false, EventResetMode.AutoReset, "TQShelf_Quit")) { quit.Set(); Thread.Sleep(800); }
        Settings.Forget();
        try { File.Delete(Shortcut); } catch (Exception) { }
        try { File.Delete(SendTo); } catch (Exception) { }
        Registry.CurrentUser.DeleteSubKeyTree(Entry, false);
        Ask.Show(null, "TQ Shelf has been removed", "You can install it again at any time.", "Done", null);
        ProcessStartInfo p = new ProcessStartInfo("cmd.exe", "/c ping -n 3 127.0.0.1 >nul & cd /d \"%LOCALAPPDATA%\" & rmdir /s /q TQShelf");
        p.CreateNoWindow = true;
        p.UseShellExecute = false;
        Process.Start(p);
    }
}

class SettingsForm : Form
{
    readonly List<PageView> pages = new List<PageView>();
    readonly Action refresh;
    public void ShowUpdateStatus() { refresh(); }
    readonly Tween intro;
    readonly Toggle shake, dragOnly, hotkey, removeAfter;
    readonly Slider strength;
    PageView current;
    int restTop;
    bool placed;
    public Action ShowShelf, Changed;

    public SettingsForm()
    {
        Text = "TQ Shelf";
        AutoScaleMode = AutoScaleMode.None;
        StartPosition = FormStartPosition.Manual;
        BackColor = Ui.Back;
        DoubleBuffered = true;

        shake = new Toggle(Icons.Swipe, "Shake the cursor to open the shelf", Settings.Shake);
        strength = new Slider(Icons.Speed, "Sensitivity", "", 1, 10, Settings.Sensitivity);
        dragOnly = new Toggle(Icons.File, "Only when dragging something", Settings.DragOnly);
        hotkey = new Toggle(Icons.Keyboard, "Ctrl + Alt + S opens the shelf", Settings.Hotkey);
        removeAfter = new Toggle(Icons.Remove, "Take things off the shelf once dragged out", Settings.RemoveAfter);
        Toggle auto = new Toggle(Icons.Rocket, "Start with Windows", Settings.AutoStart);
        ActionRow open = new ActionRow(Icons.Open, "Show the shelf now"), clear = new ActionRow(Icons.Remove, "Empty the shelf"),
            reset = new ActionRow(Icons.Reset, "Put settings back to normal"), remove = new ActionRow(Icons.Remove, "Uninstall TQ Shelf"),
            site = new ActionRow(Icons.Globe, "TQ Marketing website"), licences = new ActionRow(Icons.File, "Licences");

        Action save = delegate { Settings.Save(); if (Changed != null) Changed(); };
        shake.CheckedChanged += delegate { Settings.Shake = shake.Checked; save(); };
        strength.Changed += delegate { Settings.Sensitivity = strength.Value; save(); };
        dragOnly.CheckedChanged += delegate { Settings.DragOnly = dragOnly.Checked; save(); };
        hotkey.CheckedChanged += delegate { Settings.Hotkey = hotkey.Checked; save(); };
        removeAfter.CheckedChanged += delegate { Settings.RemoveAfter = removeAfter.Checked; save(); };
        auto.CheckedChanged += delegate { Settings.AutoStart = auto.Checked; };
        open.Click += delegate { if (ShowShelf != null) ShowShelf(); };
        clear.Click += delegate
        {
            if (Shelf.All.Count == 0 || Ask.Show(this, "Empty the shelf?", "Everything comes off the shelf. Your own files stay where they are; text and pictures that were dropped straight onto the shelf are deleted.", "Empty it", "Cancel"))
                Shelf.Remove(new List<ShelfItem>(Shelf.All));
        };
        reset.Click += delegate
        {
            if (!Ask.Show(this, "Put settings back to normal?", "The shake, sensitivity and shortcut go back to how they were at the start. What's on the shelf stays.", "Reset", "Cancel")) return;
            Settings.Defaults();
            shake.Checked = Settings.Shake; dragOnly.Checked = Settings.DragOnly; hotkey.Checked = Settings.Hotkey;
            removeAfter.Checked = Settings.RemoveAfter; strength.Value = Settings.Sensitivity;
            save();
        };
        remove.Click += delegate { Run(Application.ExecutablePath, "/uninstall"); };
        site.Click += delegate { Run(About.Website, ""); };
        licences.Click += delegate { using (LicenceForm f = new LicenceForm()) { f.Icon = Icon; f.ShowDialog(this); } };
        ActionRow update = new ActionRow(Icons.Reset, Updates.Status);
        update.Click += delegate { Updates.Run(); };
        refresh = delegate { update.Text = update.AccessibleName = Updates.Status; update.Invalidate(); };

        Add(new PageView(Icons.Home, "Home",
            new Note("Shake the cursor while you're dragging something and the shelf pops up next to it. Drop things on it, go wherever you need, then drag them back out.", 14, false, true),
            Titled("How to use it",
                new InfoRow(Icons.Swipe, "Shake while dragging", "Opens the shelf"),
                new InfoRow(Icons.Add, "Drop things on it", "Files, pictures, text, links"),
                new InfoRow(Icons.Open, "Drag them out", "Into a folder, email or chat"),
                new InfoRow(Icons.Swap, "Right-click an item", "Convert, zip, copy or remove"),
                new InfoRow(Icons.Folder, "Right-click a file in Explorer", "Send to > TQ Shelf")),
            Titled("Opening the shelf", shake, strength, dragOnly, hotkey, open)));
        Add(new PageView(Icons.Swap, "Converting",
            new Note("Right-click anything on the shelf to convert it. The new file appears on the shelf and is saved next to the original, or in Downloads for things dropped straight onto the shelf. Nothing extra needs installing.", 14, false, true),
            Titled("Pictures",
                new InfoRow(Icons.Screenshot, "PNG, JPG, BMP, GIF, TIFF", "PDF, JPG or PNG"),
                new InfoRow(Icons.Speed, "Make smaller for sending", "For WhatsApp and email"),
                new InfoRow(Icons.File, "Several pictures", "All in one PDF")),
            Titled("Documents, using your Microsoft Office",
                new InfoRow(Icons.File, "Word and text files", Converter.HasWord ? "PDF" : "Needs Microsoft Word"),
                new InfoRow(Icons.File, "Excel and CSV files", Converter.HasExcel ? "PDF" : "Needs Microsoft Excel"),
                new InfoRow(Icons.File, "PowerPoint files", Converter.HasPowerPoint ? "PDF" : "Needs Microsoft PowerPoint")),
            Titled("Anything",
                new InfoRow(Icons.Folder, "Files and folders", "Zip into one file"))));
        Add(new PageView(Icons.Settings, "Settings",
            Titled("General", auto, removeAfter),
            Titled("Reset and remove", clear, reset, remove)));
        Add(new PageView(Icons.Info, "About",
            new Hero(),
            new Note("A drop shelf for moving and converting files, in the TQ Marketing style.", 14, false, true),
            Titled("What's new",
                new InfoRow(Icons.Sparkle, "First version", ""),
                new InfoRow(Icons.Swipe, "Shake to open, drag in and out", ""),
                new InfoRow(Icons.Swap, "Converts pictures and Office files", "")),
            Titled("Updates", update),
            Titled("More", site, licences),
            new Note("\u00A9 2027 TQ Marketing", 12, false, true)));

        MinimumSize = new Size(Ui.S(400), Ui.S(420));
        Size = new Size(Ui.S(Settings.WindowW), Ui.S(Settings.WindowH));
        intro = new Tween(0, 200, delegate(float t) { Opacity = Math.Max(0.01, t); Top = restTop + Ui.S(14 * (1 - t)); });
        Go("Home");
    }
    static Group Titled(string title, params Control[] rows) { Group g = new Group(rows); g.Title = title; return g; }
    static void Run(string file, string args) { try { Process.Start(file, args); } catch (Exception) { } }

    void Add(PageView p)
    {
        pages.Add(p);
        p.Button.Click += delegate { Go(p.Button.Text); };
        p.Button.TabIndex = pages.Count;
        p.TabIndex = 100;
        Controls.Add(p.Button);
        Controls.Add(p);
    }
    public void Go(string page)
    {
        PageView next = pages.Find(delegate(PageView p) { return p.Button.Text == page; });
        if (next == null || next == current) return;
        PageView old = current;
        current = next;
        foreach (PageView p in pages) p.Button.Selected = p == next;
        Arrange();
        next.Visible = true;
        if (old != null) old.Visible = false;
    }
    void Arrange()
    {
        if (current == null || ClientSize.Width < Ui.S(100)) return;
        bool small = ClientSize.Width < Ui.S(620);
        int m = Ui.S(10), h = Ui.S(42), w = small ? Ui.S(44) : Ui.S(168), y = m;
        foreach (PageView p in pages)
        {
            p.Button.Compact = small;
            bool last = p == pages[pages.Count - 1];
            p.Button.SetBounds(m, last ? Math.Max(y, ClientSize.Height - m - h) : y, w, h);
            y += h + Ui.S(4);
        }
        int x = w + 2 * m + Math.Max(1, Ui.S(1));
        current.SetBounds(x, 0, ClientSize.Width - x, ClientSize.Height);
        Invalidate();
    }
    protected override void OnResize(EventArgs e) { base.OnResize(e); Arrange(); }
    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        if (current == null) return;
        int t = Math.Max(1, Ui.S(1));
        using (SolidBrush b = new SolidBrush(Ui.Border)) e.Graphics.FillRectangle(b, current.Left - t, 0, t, Height);
    }
    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        Native.Dwm(Handle, 20, 1);
        Native.Dwm(Handle, 35, ColorTranslator.ToWin32(Ui.Back));
    }
    public void Open()
    {
        if (Visible)
        {
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        }
        else
        {
            if (!placed)
            {
                Rectangle a = Screen.PrimaryScreen.WorkingArea;
                Size = new Size(Math.Min(Width, a.Width), Math.Min(Height, a.Height));
                Location = new Point(a.Left + (a.Width - Width) / 2, a.Top + (a.Height - Height) / 2);
                placed = true;
            }
            restTop = Top;
            if (WindowState == FormWindowState.Normal)
            {
                intro.Jump(0);
                Opacity = 0.01;
                Show();
                intro.To(1);
            }
            else Show();
        }
        Activate();
        Native.SetForegroundWindow(Handle);
    }
    protected override void OnResizeEnd(EventArgs e)
    {
        if (WindowState == FormWindowState.Normal)
        {
            Settings.WindowW = (int)(Width / Ui.Scale); Settings.WindowH = (int)(Height / Ui.Scale);
            Settings.Save();
        }
        base.OnResizeEnd(e);
    }
    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            if (intro.Value < 1) { intro.Jump(1); Top = restTop; Opacity = 1; }
            Hide();
        }
        base.OnFormClosing(e);
    }
}

// Notices a quick side-to-side shake of the pointer. Only pointer positions are looked at, never what's clicked or typed.
class ShakeWatch
{
    readonly Native.HookProc proc;
    IntPtr hook;
    bool down, dragging;
    Point downAt;
    int lastX, dir, travel;
    readonly List<int> turns = new List<int>();
    int lastShake = Environment.TickCount - 100000;
    public Action<Point> Shaken;
    public Action<Point> Released;
    public Func<Point, bool> Ignore;

    public ShakeWatch() { proc = Hook; }
    public void Start()
    {
        if (hook != IntPtr.Zero) return;
        using (Process p = Process.GetCurrentProcess()) using (ProcessModule m = p.MainModule)
            hook = Native.SetWindowsHookEx(14, proc, Native.GetModuleHandle(m.ModuleName), 0);   // WH_MOUSE_LL
    }
    public void Stop()
    {
        if (hook != IntPtr.Zero) Native.UnhookWindowsHookEx(hook);
        hook = IntPtr.Zero;
    }
    IntPtr Hook(int code, IntPtr w, IntPtr l)
    {
        if (code >= 0)
        {
            try
            {
                int msg = w.ToInt32(), x = Marshal.ReadInt32(l), y = Marshal.ReadInt32(l, 4);
                if (msg == 0x201) { down = true; dragging = false; downAt = new Point(x, y); Reset(x); }
                else if (msg == 0x202) { down = false; dragging = false; if (Released != null) Released(new Point(x, y)); }
                else if (msg == 0x200) Move(x, y);
            }
            catch (Exception) { }
        }
        return Native.CallNextHookEx(hook, code, w, l);
    }
    void Reset(int x) { turns.Clear(); travel = 0; dir = 0; lastX = x; }
    void Move(int x, int y)
    {
        if (!Settings.Shake) return;
        if (Settings.DragOnly)
        {
            if (!down) return;
            if (!dragging)
            {
                if (Math.Abs(x - downAt.X) < Ui.S(12) && Math.Abs(y - downAt.Y) < Ui.S(12)) return;
                dragging = true;
                Reset(x);
            }
        }
        int dx = x - lastX;
        lastX = x;
        if (dx == 0) return;
        int now = Environment.TickCount, s = Settings.Sensitivity;
        int need = s >= 8 ? 3 : s >= 4 ? 4 : 5, far = Ui.S(70 - 4 * s);
        int d = Math.Sign(dx);
        if (d == dir) travel += Math.Abs(dx);
        else
        {
            if (dir != 0 && travel >= far) turns.Add(now);
            dir = d;
            travel = Math.Abs(dx);
        }
        turns.RemoveAll(delegate(int t) { return unchecked(now - t) > 750; });
        if (turns.Count >= need && unchecked(now - lastShake) > 1200)
        {
            Point p = new Point(x, y);
            turns.Clear();
            if (Ignore != null && Ignore(p)) return;
            lastShake = now;
            if (Shaken != null) Shaken(p);
        }
    }
}

class App : NativeWindow
{
    readonly NotifyIcon tray = new NotifyIcon();
    readonly Control ui = new Control();
    readonly SettingsForm window = new SettingsForm();
    readonly ShelfForm shelf = new ShelfForm();
    readonly ShakeWatch shake = new ShakeWatch();
    bool hotkeyOn;

    static string Incoming { get { return Path.Combine(Shelf.Dir, "incoming.txt"); } }

    [STAThread]
    static void Main(string[] args)
    {
        string arg = args.Length > 0 ? args[0] : "";
        if (arg == "/icon")
        {
            try { Ui.SaveIco(Path.Combine(Path.GetDirectoryName(Application.ExecutablePath), "TQShelf.ico")); } catch (Exception) { }
            return;
        }
        if (arg == "/selftest") { Environment.Exit(SelfTest.Run(args.Length > 1 ? args[1] : ".")); return; }
        // If something goes wrong, say what in a file rather than vanishing.
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
        Application.ThreadException += delegate(object s, ThreadExceptionEventArgs e) { Crash(e.Exception); };
        AppDomain.CurrentDomain.UnhandledException += delegate(object s, UnhandledExceptionEventArgs e) { Crash(e.ExceptionObject as Exception); };
        Native.SetProcessDPIAware();
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) Ui.Scale = g.DpiX / 96f;
        if (arg == "/uninstall") { Installer.Remove(); return; }
        bool first;
        using (Mutex m = new Mutex(true, "TQShelf_SingleInstance", out first))
        using (EventWaitHandle show = new EventWaitHandle(false, EventResetMode.AutoReset, "TQShelf_Show"))
        using (EventWaitHandle quit = new EventWaitHandle(false, EventResetMode.AutoReset, "TQShelf_Quit"))
        using (EventWaitHandle add = new EventWaitHandle(false, EventResetMode.AutoReset, "TQShelf_Add"))
        {
            if (arg == "/add")
            {
                Hand(args);
                if (!first) { add.Set(); return; }
            }
            if (!first) { if (arg == "/shelf") add.Set(); else show.Set(); return; }   // already running
            Settings.Load();
            bool fresh = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\TQShelf") == null;
            if (arg == "/setup") { Installer.Register(fresh); Settings.Save(); }
            Shelf.Load();
            App app = new App();
            ThreadPool.RegisterWaitForSingleObject(show, delegate { app.Post(app.ShowWindow); }, null, -1, false);
            ThreadPool.RegisterWaitForSingleObject(quit, delegate { app.Post(app.Exit); }, null, -1, false);
            ThreadPool.RegisterWaitForSingleObject(add, delegate { app.Post(app.TakeIncoming); }, null, -1, false);
            if (arg == "/add" || arg == "/shelf") app.Post(app.TakeIncoming);
            else if (arg != "/tray") app.ShowWindow();
            Application.Run();
            GC.KeepAlive(app);
        }
    }
    static int crashes;
    static void Crash(Exception x)
    {
        try
        {
            Directory.CreateDirectory(Shelf.Dir);
            File.AppendAllText(Path.Combine(Shelf.Dir, "problems.txt"), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " version " + About.Version + "\r\n" + x + "\r\n\r\n");
        }
        catch (Exception) { }
        if (++crashes > 20) Environment.Exit(1);
    }
    // "Send to > TQ Shelf" starts a second copy, which passes the files over and closes.
    static void Hand(string[] args)
    {
        try
        {
            Directory.CreateDirectory(Shelf.Dir);
            using (Mutex m = new Mutex(false, "TQShelf_Incoming"))
            {
                m.WaitOne(3000);
                try
                {
                    List<string> files = new List<string>();
                    for (int i = 1; i < args.Length; i++) files.Add(args[i]);
                    File.AppendAllText(Incoming, string.Join("\r\n", files.ToArray()) + "\r\n");
                }
                finally { m.ReleaseMutex(); }
            }
        }
        catch (Exception) { }
    }
    void TakeIncoming()
    {
        try
        {
            using (Mutex m = new Mutex(false, "TQShelf_Incoming"))
            {
                m.WaitOne(3000);
                try
                {
                    if (File.Exists(Incoming))
                    {
                        foreach (string f in File.ReadAllLines(Incoming)) if (f.Trim() != "") Shelf.AddFile(f.Trim(), false);
                        File.Delete(Incoming);
                    }
                }
                finally { m.ReleaseMutex(); }
            }
        }
        catch (Exception) { }
        shelf.ShowAt(Cursor.Position, false);
    }

    App()
    {
        CreateHandle(new CreateParams());
        IntPtr force = ui.Handle;   // lets background threads reach the UI thread
        window.Icon = Ui.LogoIcon(Ui.S(32));
        window.ShowShelf = delegate { shelf.ShowAt(Cursor.Position, false); };
        window.Changed = Apply;
        Shelf.Changed = delegate { Post(shelf.Refresh2); };

        shake.Shaken = delegate(Point p) { Post(delegate { shelf.ShowAt(p, true); }); };
        shake.Released = delegate(Point p) { Post(delegate { shelf.Released(p); }); };
        shake.Ignore = delegate(Point p) { return shelf.Visible; };

        FlyMenu menu = new FlyMenu();
        menu.Add("Show the shelf", Icons.Open, delegate { shelf.ShowAt(Cursor.Position, false); });
        menu.Add("Settings", Icons.Settings, ShowWindow);
        menu.Add("About", Icons.Info, delegate { window.Go("About"); ShowWindow(); });
        menu.Items.Add(new ToolStripSeparator());
        menu.Add("Exit", Icons.Exit, Exit);
        tray.ContextMenuStrip = menu;
        tray.MouseClick += delegate(object s, MouseEventArgs e)
        {
            if (e.Button != MouseButtons.Left) return;
            if (shelf.Visible) shelf.Hide(); else shelf.ShowAt(Cursor.Position, false);
        };
        tray.Icon = Ui.LogoIcon(SystemInformation.SmallIconSize.Width);
        tray.Text = "TQ Shelf";
        tray.Visible = true;
        tray.BalloonTipClicked += delegate { window.Go("About"); ShowWindow(); };
        Updates.Changed = delegate(bool found)
        {
            Post(delegate
            {
                window.ShowUpdateStatus();
                if (found) tray.ShowBalloonTip(8000, "TQ Shelf", "A new version is ready. Click here to update.", ToolTipIcon.Info);
            });
        };
        Updates.Start();
        Apply();
    }

    void Apply()
    {
        if (Settings.Shake) shake.Start(); else shake.Stop();
        if (Settings.Hotkey && !hotkeyOn) hotkeyOn = Native.RegisterHotKey(Handle, 1, 0x4003, 0x53);   // Ctrl+Alt+S
        else if (!Settings.Hotkey && hotkeyOn) { Native.UnregisterHotKey(Handle, 1); hotkeyOn = false; }
    }
    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x312 && m.WParam.ToInt32() == 1)
        {
            if (shelf.Visible) shelf.Hide(); else shelf.ShowAt(Cursor.Position, false);
            return;
        }
        base.WndProc(ref m);
    }

    void Post(Action a) { try { ui.BeginInvoke(a); } catch (InvalidOperationException) { } }
    void ShowWindow() { window.Open(); }
    void Exit() { shake.Stop(); tray.Visible = false; Application.Exit(); }
}

// Used by the automatic build on GitHub to check that converting works, with no screen needed.
static class SelfTest
{
    public static int Run(string dir)
    {
        StringBuilder log = new StringBuilder();
        bool ok = true;
        Action<string, bool> check = delegate(string what, bool good) { log.AppendLine((good ? "PASS " : "FAIL ") + what); if (!good) ok = false; };
        try
        {
            Directory.CreateDirectory(dir);
            dir = Path.GetFullPath(dir);
            string a = Path.Combine(dir, "Test picture.png"), b = Path.Combine(dir, "Wide picture.jpg");
            using (Bitmap p = new Bitmap(800, 1000))
            using (Graphics g = Graphics.FromImage(p))
            {
                g.Clear(Color.Transparent);
                using (SolidBrush br = new SolidBrush(Ui.Solid)) g.FillEllipse(br, 100, 100, 600, 600);
                p.Save(a, ImageFormat.Png);
            }
            using (Bitmap p = new Bitmap(2400, 1200))
            using (Graphics g = Graphics.FromImage(p))
            {
                g.Clear(Ui.Back);
                using (SolidBrush br = new SolidBrush(Ui.Accent)) g.FillRectangle(br, 200, 200, 2000, 800);
                p.Save(b, ImageFormat.Jpeg);
            }
            ShelfItem ia = new ShelfItem { Path = a }, ib = new ShelfItem { Path = b };
            string pdf = Converter.ToPdf(ia);
            check("picture to PDF", File.Exists(pdf) && Encoding.ASCII.GetString(File.ReadAllBytes(pdf), 0, 5) == "%PDF-");
            string both = Converter.OnePdf(new List<ShelfItem> { ia, ib });
            check("two pictures in one PDF", File.Exists(both) && new FileInfo(both).Length > new FileInfo(pdf).Length);
            string jpg = Converter.ToJpg(ia);
            check("PNG to JPG", File.Exists(jpg) && new FileInfo(jpg).Length > 1000);
            string png = Converter.ToPng(ib);
            check("JPG to PNG", File.Exists(png) && new FileInfo(png).Length > 1000);
            string small = Converter.Smaller(ib);
            using (Image i = Image.FromFile(small)) check("smaller picture (" + i.Width + "x" + i.Height + ")", i.Width == 1600 && i.Height == 800);
            string zip = Converter.Zip(new List<ShelfItem> { ia, ib });
            using (ZipArchive z = ZipFile.OpenRead(zip)) check("zip with 2 files", z.Entries.Count == 2);
            using (Bitmap t = Thumbs.Make(a, 128)) check("thumbnail", t != null && t.Width > 0);
            log.AppendLine("Word: " + Converter.HasWord + ", Excel: " + Converter.HasExcel + ", PowerPoint: " + Converter.HasPowerPoint);
        }
        catch (Exception x) { check("no errors: " + x, false); }
        File.WriteAllText(Path.Combine(dir, "report.txt"), log.ToString());
        return ok ? 0 : 1;
    }
}
