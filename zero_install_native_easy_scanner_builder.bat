@echo off
setlocal
title Easy Scanner - Zero-Install Native Builder

:: Switch to the folder where this .bat file is located
cd /d "%~dp0"

echo ========================================================
echo   Easy Scanner - Zero-Install Native Windows Builder
echo ========================================================
echo.
echo No Python, no downloads, and no extra installs needed!
echo Using Windows' built-in .NET compiler...
echo.

:: 1. Locate Windows' built-in C# compiler (pre-installed on Windows 10 & 11)
set "CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" set "CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe"

if not exist "%CSC%" (
    echo [ERROR] Built-in Windows .NET Framework 4 compiler was not found.
    echo Please enable .NET Framework 4.8 in Windows Features and try again.
    echo.
    pause
    exit /b 1
)

:: 2. Extract the embedded C# source code into a temporary file
set "SRC_BAT=%~f0"
set "TMP_CS=%TEMP%\EasyScanner_NativeBuild.cs"
set "OUT_EXE=%~dp0Easy Scanner.exe"

echo [1/2] Preparing native Windows app source...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$c = Get-Content -LiteralPath $env:SRC_BAT -Raw -Encoding UTF8; $m = '/*===CSHARP_' + 'START===*/'; $parts = $c.Split([string[]]@($m), [StringSplitOptions]::None); [IO.File]::WriteAllText($env:TMP_CS, $parts[1], (New-Object Text.UTF8Encoding($false)))"

if not exist "%TMP_CS%" (
    echo [ERROR] Could not prepare source file.
    pause
    exit /b 1
)

:: 3. Compile directly into a standalone native Windows .exe
echo [2/2] Compiling "Easy Scanner.exe"...
"%CSC%" /nologo /target:winexe /optimize+ /out:"%OUT_EXE%" ^
    /r:System.dll ^
    /r:System.Drawing.dll ^
    /r:System.Windows.Forms.dll ^
    "%TMP_CS%"

set "BUILD_ERR=%errorlevel%"

:: Clean up temporary source file immediately
if exist "%TMP_CS%" del /f /q "%TMP_CS%"

if not "%BUILD_ERR%"=="0" (
    echo.
    echo [ERROR] Compilation failed. See details above.
    echo.
    pause
    exit /b 1
)

echo.
echo ========================================================
echo   SUCCESS! "Easy Scanner.exe" is ready!
echo ========================================================
echo It is a completely standalone native Windows app (~50 KB).
echo Just copy "Easy Scanner.exe" to your grandparents' Desktop!
echo.

:: Open File Explorer with the new EXE highlighted
explorer /select,"%OUT_EXE%"

pause
endlocal
exit /b 0

/*===CSHARP_START===*/
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace EasyScannerNative
{
    // =========================================================================
    // DATA MODELS & PRESETS
    // =========================================================================

    public class ScannerDeviceInfo
    {
        public string Id;
        public string Name;
        public bool IsVirtual;
    }

    public class ScannedPage
    {
        public Bitmap Image;
        public int Dpi;
    }

    public class ScanPreset
    {
        public string Key;
        public string Title;
        public string Subtitle;
        public int Dpi;
        public int WiaIntent; // 1 = Color, 2 = Grayscale, 4 = Text/B&W
    }

    // =========================================================================
    // NATIVE WINDOWS WIA SCANNER BACKEND (ZERO EXTERNAL DEPENDENCIES)
    // =========================================================================

    public static class WiaScannerBackend
    {
        // Microsoft WIA Property IDs
        private const int WIA_PROP_INTENT = 6146;
        private const int WIA_PROP_HRES = 6147;
        private const int WIA_PROP_VRES = 6148;
        private const int WIA_PROP_HSTART = 6149;
        private const int WIA_PROP_VSTART = 6150;
        private const int WIA_PROP_HEXTENT = 6151;
        private const int WIA_PROP_VEXTENT = 6152;
        private const int WIA_PROP_BRIGHTNESS = 6154;
        private const int WIA_PROP_CONTRAST = 6155;
        private const string WIA_FORMAT_BMP = "{B96B3CAB-0728-11D3-9D7B-0000F81EF32E}";

        // Paper sizes in millimeters (Brother DCP-1610W flatbed max ~215.9 x 297 mm)
        public static readonly Dictionary<string, SizeF> PaperSizesMm = new Dictionary<string, SizeF>
        {
            { "A4 (210 x 297 mm)", new SizeF(210.0f, 297.0f) },
            { "Letter (215.9 x 279.4 mm)", new SizeF(215.9f, 279.4f) },
            { "A5 (148 x 210 mm)", new SizeF(148.0f, 210.0f) },
            { "Receipt / Photo (100 x 150 mm)", new SizeF(100.0f, 150.0f) },
            { "Full Scanner Bed", SizeF.Empty }
        };

        // Late-bound COM helpers so no Interop.WIA.dll is ever needed
        private static object GetProp(object obj, string name)
        {
            return obj.GetType().InvokeMember(name, BindingFlags.GetProperty, null, obj, null);
        }

        private static object GetIndexedProp(object obj, string name, object index)
        {
            return obj.GetType().InvokeMember(name, BindingFlags.GetProperty, null, obj, new object[] { index });
        }

        private static void SetProp(object obj, string name, object value)
        {
            obj.GetType().InvokeMember(name, BindingFlags.SetProperty, null, obj, new object[] { value });
        }

        private static object CallMethod(object obj, string name, params object[] args)
        {
            return obj.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, obj, args);
        }

        public static List<ScannerDeviceInfo> ListScanners()
        {
            List<ScannerDeviceInfo> list = new List<ScannerDeviceInfo>();
            object manager = null;

            try
            {
                Type mgrType = Type.GetTypeFromProgID("WIA.DeviceManager");
                if (mgrType != null)
                {
                    manager = Activator.CreateInstance(mgrType);
                    object infos = GetProp(manager, "DeviceInfos");
                    int count = Convert.ToInt32(GetProp(infos, "Count"));

                    for (int i = 1; i <= count; i++)
                    {
                        object info = GetIndexedProp(infos, "Item", i);
                        int devType = Convert.ToInt32(GetProp(info, "Type"));
                        if (devType == 1) // 1 == ScannerDeviceType
                        {
                            string devId = Convert.ToString(GetProp(info, "DeviceID"));
                            string devName = "WIA Scanner";
                            try
                            {
                                object props = GetProp(info, "Properties");
                                object nameProp = GetIndexedProp(props, "Item", "Name");
                                devName = Convert.ToString(GetProp(nameProp, "Value"));
                            }
                            catch { }

                            list.Add(new ScannerDeviceInfo
                            {
                                Id = devId,
                                Name = devName,
                                IsVirtual = false
                            });
                        }
                    }
                }
            }
            catch
            {
                // If WIA service is unavailable, fall back cleanly to Demo Mode
            }
            finally
            {
                if (manager != null && Marshal.IsComObject(manager))
                {
                    Marshal.ReleaseComObject(manager);
                }
            }

            // Put Brother / DCP-1610W scanners at the top of the list
            list.Sort(delegate(ScannerDeviceInfo a, ScannerDeviceInfo b)
            {
                int pa = (a.Name.IndexOf("1610", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          a.Name.IndexOf("brother", StringComparison.OrdinalIgnoreCase) >= 0) ? 0 : 1;
                int pb = (b.Name.IndexOf("1610", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          b.Name.IndexOf("brother", StringComparison.OrdinalIgnoreCase) >= 0) ? 0 : 1;
                return pa.CompareTo(pb);
            });

            list.Add(new ScannerDeviceInfo
            {
                Id = "VIRTUAL_DEMO",
                Name = "Virtual Test Scanner (Demo Mode)",
                IsVirtual = true
            });

            return list;
        }

        private static void TrySetWiaProperty(object item, int propId, int value)
        {
            try
            {
                object props = GetProp(item, "Properties");
                int count = Convert.ToInt32(GetProp(props, "Count"));
                for (int i = 1; i <= count; i++)
                {
                    object prop = GetIndexedProp(props, "Item", i);
                    int id = Convert.ToInt32(GetProp(prop, "PropertyID"));
                    if (id == propId)
                    {
                        bool isReadOnly = Convert.ToBoolean(GetProp(prop, "IsReadOnly"));
                        if (!isReadOnly)
                        {
                            int val = value;
                            try
                            {
                                int subType = Convert.ToInt32(GetProp(prop, "SubType"));
                                if (subType == 1) // RangeSubType
                                {
                                    int minVal = Convert.ToInt32(GetProp(prop, "SubTypeMin"));
                                    int maxVal = Convert.ToInt32(GetProp(prop, "SubTypeMax"));
                                    if (val < minVal) val = minVal;
                                    if (val > maxVal) val = maxVal;
                                }
                            }
                            catch { }
                            SetProp(prop, "Value", val);
                        }
                        return;
                    }
                }
            }
            catch
            {
                // Ignore unsupported properties on specific drivers
            }
        }

        public static Bitmap Scan(ScannerDeviceInfo scanner, int dpi, int wiaIntent, string paperKey, int brightness, int contrast)
        {
            if (scanner == null || scanner.IsVirtual)
            {
                return ScanVirtual(dpi, wiaIntent, paperKey);
            }

            string tmpPath = Path.Combine(Path.GetTempPath(), "easyscan_" + Guid.NewGuid().ToString("N") + ".bmp");
            object manager = null;

            try
            {
                Type mgrType = Type.GetTypeFromProgID("WIA.DeviceManager");
                manager = Activator.CreateInstance(mgrType);
                object infos = GetProp(manager, "DeviceInfos");
                int count = Convert.ToInt32(GetProp(infos, "Count"));

                object device = null;
                for (int i = 1; i <= count; i++)
                {
                    object info = GetIndexedProp(infos, "Item", i);
                    string id = Convert.ToString(GetProp(info, "DeviceID"));
                    if (id == scanner.Id)
                    {
                        device = CallMethod(info, "Connect");
                        break;
                    }
                }

                if (device == null)
                {
                    throw new Exception("Could not connect to the scanner. Please make sure the Brother DCP-1610W is turned ON and connected.");
                }

                // Item 1 is the flatbed scanner on Brother DCP/MFC printers
                object items = GetProp(device, "Items");
                object item = GetIndexedProp(items, "Item", 1);

                TrySetWiaProperty(item, WIA_PROP_INTENT, wiaIntent);
                TrySetWiaProperty(item, WIA_PROP_HRES, dpi);
                TrySetWiaProperty(item, WIA_PROP_VRES, dpi);
                TrySetWiaProperty(item, WIA_PROP_HSTART, 0);
                TrySetWiaProperty(item, WIA_PROP_VSTART, 0);

                SizeF mm;
                if (PaperSizesMm.TryGetValue(paperKey, out mm) && !mm.IsEmpty)
                {
                    int wPx = (int)Math.Round((mm.Width / 25.4f) * dpi);
                    int hPx = (int)Math.Round((mm.Height / 25.4f) * dpi);
                    TrySetWiaProperty(item, WIA_PROP_HEXTENT, wPx);
                    TrySetWiaProperty(item, WIA_PROP_VEXTENT, hPx);
                }

                if (brightness != 0) TrySetWiaProperty(item, WIA_PROP_BRIGHTNESS, brightness * 10);
                if (contrast != 0) TrySetWiaProperty(item, WIA_PROP_CONTRAST, contrast * 10);

                object wiaImg = CallMethod(item, "Transfer", WIA_FORMAT_BMP);
                CallMethod(wiaImg, "SaveFile", tmpPath);

                using (FileStream fs = new FileStream(tmpPath, FileMode.Open, FileAccess.Read))
                using (Image raw = Image.FromStream(fs))
                {
                    Bitmap copy = new Bitmap(raw.Width, raw.Height, PixelFormat.Format24bppRgb);
                    copy.SetResolution(dpi, dpi);
                    using (Graphics g = Graphics.FromImage(copy))
                    {
                        g.DrawImage(raw, 0, 0, raw.Width, raw.Height);
                    }
                    return copy;
                }
            }
            finally
            {
                if (File.Exists(tmpPath))
                {
                    try { File.Delete(tmpPath); } catch { }
                }
                if (manager != null && Marshal.IsComObject(manager))
                {
                    Marshal.ReleaseComObject(manager);
                }
            }
        }

        private static Bitmap ScanVirtual(int dpi, int wiaIntent, string paperKey)
        {
            Thread.Sleep(700); // Brief realistic scan delay
            SizeF mm;
            if (!PaperSizesMm.TryGetValue(paperKey, out mm) || mm.IsEmpty)
            {
                mm = new SizeF(210f, 297f);
            }

            int previewDpi = Math.Min(dpi, 150);
            int w = (int)((mm.Width / 25.4f) * previewDpi);
            int h = (int)((mm.Height / 25.4f) * previewDpi);

            Bitmap bmp = new Bitmap(w, h, PixelFormat.Format24bppRgb);
            bmp.SetResolution(dpi, dpi);

            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.Clear(Color.White);
                g.SmoothingMode = SmoothingMode.AntiAlias;

                int m = (int)(w * 0.08f);
                Color headerColor = (wiaIntent == 1) ? Color.FromArgb(30, 58, 138) : Color.FromArgb(40, 40, 40);

                using (SolidBrush hb = new SolidBrush(headerColor))
                {
                    g.FillRectangle(hb, m, m, w - 2 * m, (int)(h * 0.08f));
                }

                using (Font titleFont = new Font("Segoe UI", 18, FontStyle.Bold))
                using (Font bodyFont = new Font("Segoe UI", 12, FontStyle.Regular))
                using (SolidBrush whiteBrush = new SolidBrush(Color.White))
                using (SolidBrush textBrush = new SolidBrush(Color.FromArgb(45, 55, 72)))
                using (SolidBrush lineBrush = new SolidBrush(Color.FromArgb(203, 213, 225)))
                {
                    g.DrawString("SAMPLE SCANNED DOCUMENT", titleFont, whiteBrush, m + 16, m + (int)(h * 0.02f));

                    int y = m + (int)(h * 0.12f);
                    string modeText = (wiaIntent == 1) ? "Color" : "Black & White";
                    string[] lines = new string[]
                    {
                        "Scanner: Brother DCP-1610W (Demo Mode)",
                        "Date: " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"),
                        "Quality: " + dpi + " DPI | " + modeText + " | " + paperKey,
                        "",
                        "This is a sample page because no physical scanner is connected.",
                        "Connect your Brother DCP-1610W and click 'Find Scanner'."
                    };

                    for (int i = 0; i < lines.Length; i++)
                    {
                        g.DrawString(lines[i], bodyFont, textBrush, m, y);
                        y += 30;
                    }

                    y += 30;
                    for (int i = 0; i < 12; i++)
                    {
                        int lw = (i % 4 == 3) ? (int)((w - 2 * m) * 0.65f) : (w - 2 * m);
                        g.FillRectangle(lineBrush, m, y, lw, 10);
                        y += 34;
                    }
                }
            }
            return bmp;
        }
    }

    // =========================================================================
    // ZERO-DEPENDENCY MULTI-PAGE PDF WRITER
    // =========================================================================

    public static class SimplePdfWriter
    {
        public static void SavePagesAsPdf(List<ScannedPage> pages, string filePath)
        {
            ImageCodecInfo jpegCodec = GetJpegCodec();
            EncoderParameters encParams = new EncoderParameters(1);
            encParams.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 88L);

            using (MemoryStream ms = new MemoryStream())
            {
                WriteAscii(ms, "%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");

                int pageCount = pages.Count;
                int totalObjs = 2 + pageCount * 3;
                long[] offsets = new long[totalObjs + 1];

                // 1 0 obj: Catalog
                offsets[1] = ms.Position;
                WriteAscii(ms, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");

                // 2 0 obj: Pages root
                offsets[2] = ms.Position;
                StringBuilder kids = new StringBuilder();
                for (int i = 0; i < pageCount; i++)
                {
                    kids.Append((3 + i * 3).ToString(CultureInfo.InvariantCulture));
                    kids.Append(" 0 R ");
                }
                WriteAscii(ms, string.Format(
                    CultureInfo.InvariantCulture,
                    "2 0 obj\n<< /Type /Pages /Kids [{0}] /Count {1} >>\nendobj\n",
                    kids.ToString().Trim(),
                    pageCount));

                // Write each page (Page Obj, Image XObject, Content Stream)
                for (int i = 0; i < pageCount; i++)
                {
                    Bitmap bmp = pages[i].Image;
                    int dpi = pages[i].Dpi > 0 ? pages[i].Dpi : 200;

                    byte[] jpegBytes;
                    using (MemoryStream jms = new MemoryStream())
                    {
                        bmp.Save(jms, jpegCodec, encParams);
                        jpegBytes = jms.ToArray();
                    }

                    double wPt = bmp.Width * 72.0 / dpi;
                    double hPt = bmp.Height * 72.0 / dpi;

                    int pageObjId = 3 + i * 3;
                    int imgObjId = 4 + i * 3;
                    int contentObjId = 5 + i * 3;

                    // Page Object
                    offsets[pageObjId] = ms.Position;
                    WriteAscii(ms, string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {1:F2} {2:F2}] /Resources << /XObject << /Im0 {3} 0 R >> >> /Contents {4} 0 R >>\nendobj\n",
                        pageObjId, wPt, hPt, imgObjId, contentObjId));

                    // Image XObject
                    offsets[imgObjId] = ms.Position;
                    WriteAscii(ms, string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} 0 obj\n<< /Type /XObject /Subtype /Image /Width {1} /Height {2} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {3} >>\nstream\n",
                        imgObjId, bmp.Width, bmp.Height, jpegBytes.Length));
                    ms.Write(jpegBytes, 0, jpegBytes.Length);
                    WriteAscii(ms, "\nendstream\nendobj\n");

                    // Content Stream
                    string contentStr = string.Format(
                        CultureInfo.InvariantCulture,
                        "q\n{0:F2} 0 0 {1:F2} 0 0 cm\n/Im0 Do\nQ\n",
                        wPt, hPt);
                    byte[] contentBytes = Encoding.ASCII.GetBytes(contentStr);

                    offsets[contentObjId] = ms.Position;
                    WriteAscii(ms, string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} 0 obj\n<< /Length {1} >>\nstream\n",
                        contentObjId, contentBytes.Length));
                    ms.Write(contentBytes, 0, contentBytes.Length);
                    WriteAscii(ms, "\nendstream\nendobj\n");
                }

                // Cross-reference table
                long xrefPos = ms.Position;
                WriteAscii(ms, string.Format(CultureInfo.InvariantCulture, "xref\n0 {0}\n", totalObjs + 1));
                WriteAscii(ms, "0000000000 65535 f \n");
                for (int id = 1; id <= totalObjs; id++)
                {
                    WriteAscii(ms, string.Format(CultureInfo.InvariantCulture, "{0:D10} 00000 n \n", offsets[id]));
                }

                // Trailer
                WriteAscii(ms, string.Format(
                    CultureInfo.InvariantCulture,
                    "trailer\n<< /Size {0} /Root 1 0 R >>\nstartxref\n{1}\n%%EOF\n",
                    totalObjs + 1, xrefPos));

                File.WriteAllBytes(filePath, ms.ToArray());
            }
        }

        private static void WriteAscii(Stream s, string text)
        {
            byte[] b = Encoding.ASCII.GetBytes(text);
            s.Write(b, 0, b.Length);
        }

        private static ImageCodecInfo GetJpegCodec()
        {
            ImageCodecInfo[] codecs = ImageCodecInfo.GetImageEncoders();
            for (int i = 0; i < codecs.Length; i++)
            {
                if (codecs[i].MimeType == "image/jpeg") return codecs[i];
            }
            return codecs[0];
        }
    }

    // =========================================================================
    // MAIN GRANDPARENT-FRIENDLY WINDOWS FORMS UI
    // =========================================================================

    public class MainForm : Form
    {
        // Theme Palette
        private readonly Color ColBg = Color.FromArgb(241, 245, 249);
        private readonly Color ColCard = Color.White;
        private readonly Color ColCanvas = Color.FromArgb(226, 232, 240);
        private readonly Color ColBorder = Color.FromArgb(203, 213, 225);
        private readonly Color ColText = Color.FromArgb(15, 23, 42);
        private readonly Color ColMuted = Color.FromArgb(71, 85, 105);
        private readonly Color ColBlue = Color.FromArgb(37, 99, 235);
        private readonly Color ColBlueDark = Color.FromArgb(29, 78, 216);
        private readonly Color ColBlueLight = Color.FromArgb(219, 234, 254);
        private readonly Color ColGreen = Color.FromArgb(22, 163, 74);
        private readonly Color ColGreenDark = Color.FromArgb(21, 128, 61);
        private readonly Color ColGreenLight = Color.FromArgb(220, 252, 231);
        private readonly Color ColRed = Color.FromArgb(220, 38, 38);
        private readonly Color ColRedLight = Color.FromArgb(254, 226, 226);
        private readonly Color ColDisabled = Color.FromArgb(148, 163, 184);

        // State
        private List<ScannerDeviceInfo> _scanners = new List<ScannerDeviceInfo>();
        private int _selectedScannerIdx = 0;
        private List<ScannedPage> _pages = new List<ScannedPage>();
        private int _currentPageIdx = -1;
        private bool _isScanning = false;

        // Settings
        private string _selectedPresetKey = "Color Document";
        private string _paperSizeKey = "A4 (210 x 297 mm)";
        private int _brightness = 0;
        private int _contrast = 0;
        private string _saveFolder;

        private readonly List<ScanPreset> _presets = new List<ScanPreset>
        {
            new ScanPreset { Key = "Color Document", Title = "Color Document", Subtitle = "Letters, forms & bills", Dpi = 200, WiaIntent = 1 },
            new ScanPreset { Key = "Black & White", Title = "Black & White", Subtitle = "Clear text, smaller file", Dpi = 200, WiaIntent = 2 },
            new ScanPreset { Key = "Color Photo", Title = "Color Photo", Subtitle = "Extra sharp for pictures", Dpi = 300, WiaIntent = 1 }
        };

        // UI Controls
        private Label _lblStatusPill;
        private Button _btnFindScanner;
        private Dictionary<string, Button> _presetButtons = new Dictionary<string, Button>();
        private Button _btnScan;
        private ProgressBar _progressBar;
        private Label _lblScanStatus;
        private Button _btnSave;
        private Label _lblSaveDest;

        private Button _btnPrev;
        private Button _btnNext;
        private Label _lblPageCounter;
        private Button _btnRotate;
        private Button _btnDelete;
        private Panel _previewPanel;

        public MainForm()
        {
            _saveFolder = GetDefaultSaveFolder();

            this.Text = "Easy Scanner";
            this.Size = new Size(1060, 720);
            this.MinimumSize = new Size(920, 640);
            this.StartPosition = FormStartPosition.CenterScreen;
            this.BackColor = ColBg;
            this.Font = new Font("Segoe UI", 10F);

            BuildUi();
            UpdatePresetStyles();
            UpdateControlsState();
            RefreshScanners();
        }

        private string GetDefaultSaveFolder()
        {
            string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            string baseDir = Directory.Exists(desktop)
                ? desktop
                : Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
            string folder = Path.Combine(baseDir, "Scanned Documents");
            try { Directory.CreateDirectory(folder); } catch { folder = baseDir; }
            return folder;
        }

        private Button CreateFlatButton(string text, Color bg, Color fg, Font font, int height)
        {
            Button b = new Button();
            b.Text = text;
            b.BackColor = bg;
            b.ForeColor = fg;
            b.Font = font;
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderSize = 0;
            b.Cursor = Cursors.Hand;
            b.Height = height;
            return b;
        }

        private void BuildUi()
        {
            // -----------------------------------------------------------------
            // TOP HEADER BAR
            // -----------------------------------------------------------------
            Panel header = new Panel();
            header.Dock = DockStyle.Top;
            header.Height = 68;
            header.BackColor = ColCard;
            this.Controls.Add(header);

            Panel divider = new Panel();
            divider.Dock = DockStyle.Top;
            divider.Height = 2;
            divider.BackColor = ColBorder;
            this.Controls.Add(divider);
            divider.BringToFront();

            Label lblTitle = new Label();
            lblTitle.Text = "Easy Scanner";
            lblTitle.Font = new Font("Segoe UI", 20F, FontStyle.Bold);
            lblTitle.ForeColor = ColText;
            lblTitle.AutoSize = true;
            lblTitle.Location = new Point(22, 16);
            header.Controls.Add(lblTitle);

            _lblStatusPill = new Label();
            _lblStatusPill.Text = "  Looking for scanner...  ";
            _lblStatusPill.Font = new Font("Segoe UI", 10.5F, FontStyle.Bold);
            _lblStatusPill.BackColor = ColCanvas;
            _lblStatusPill.ForeColor = ColText;
            _lblStatusPill.AutoSize = true;
            _lblStatusPill.Padding = new Padding(10, 6, 10, 6);
            _lblStatusPill.Location = new Point(235, 19);
            header.Controls.Add(_lblStatusPill);

            Button btnSettings = CreateFlatButton("Settings", ColCanvas, ColText, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            btnSettings.Width = 105;
            btnSettings.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnSettings.Location = new Point(header.Width - 125, 15);
            btnSettings.Click += delegate { OpenSettingsDialog(); };
            header.Controls.Add(btnSettings);

            _btnFindScanner = CreateFlatButton("Find Scanner", ColCanvas, ColText, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            _btnFindScanner.Width = 130;
            _btnFindScanner.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            _btnFindScanner.Location = new Point(header.Width - 265, 15);
            _btnFindScanner.Click += delegate { RefreshScanners(); };
            header.Controls.Add(_btnFindScanner);

            // -----------------------------------------------------------------
            // MAIN BODY CONTAINER
            // -----------------------------------------------------------------
            Panel body = new Panel();
            body.Dock = DockStyle.Fill;
            body.Padding = new Padding(18);
            body.BackColor = ColBg;
            this.Controls.Add(body);
            body.BringToFront();

            // =================================================================
            // LEFT PANEL (1-2-3 BIG STEPS)
            // =================================================================
            Panel leftCard = new Panel();
            leftCard.Dock = DockStyle.Left;
            leftCard.Width = 355;
            leftCard.BackColor = ColCard;
            leftCard.Padding = new Padding(20, 18, 20, 18);
            body.Controls.Add(leftCard);

            // Step 3 docked at bottom so it never gets crowded
            Panel bottomSaveBox = new Panel();
            bottomSaveBox.Dock = DockStyle.Bottom;
            bottomSaveBox.Height = 128;
            bottomSaveBox.BackColor = ColCard;
            leftCard.Controls.Add(bottomSaveBox);

            Label lblStep3 = new Label();
            lblStep3.Text = "3. Save when finished";
            lblStep3.Font = new Font("Segoe UI", 13F, FontStyle.Bold);
            lblStep3.ForeColor = ColText;
            lblStep3.AutoSize = true;
            lblStep3.Location = new Point(0, 6);
            bottomSaveBox.Controls.Add(lblStep3);

            _btnSave = CreateFlatButton("SAVE DOCUMENT", ColDisabled, Color.White, new Font("Segoe UI", 15F, FontStyle.Bold), 58);
            _btnSave.Width = 315;
            _btnSave.Location = new Point(0, 38);
            _btnSave.Enabled = false;
            _btnSave.Click += delegate { SaveQuickPdf(); };
            bottomSaveBox.Controls.Add(_btnSave);

            _lblSaveDest = new Label();
            _lblSaveDest.Font = new Font("Segoe UI", 9F);
            _lblSaveDest.ForeColor = ColMuted;
            _lblSaveDest.AutoSize = true;
            _lblSaveDest.Location = new Point(0, 102);
            bottomSaveBox.Controls.Add(_lblSaveDest);
            UpdateSaveFolderLabel();

            // Step 1 & Step 2 at top
            int y = 18;

            Label lblStep1 = new Label();
            lblStep1.Text = "1. What are you scanning?";
            lblStep1.Font = new Font("Segoe UI", 13F, FontStyle.Bold);
            lblStep1.ForeColor = ColText;
            lblStep1.AutoSize = true;
            lblStep1.Location = new Point(20, y);
            leftCard.Controls.Add(lblStep1);
            y += 34;

            for (int i = 0; i < _presets.Count; i++)
            {
                ScanPreset p = _presets[i];
                string presetKey = p.Key;
                Button btn = new Button();
                btn.Text = p.Title + "\n" + p.Subtitle;
                btn.TextAlign = ContentAlignment.MiddleLeft;
                btn.Padding = new Padding(12, 0, 0, 0);
                btn.Font = new Font("Segoe UI", 10.5F, FontStyle.Bold);
                btn.FlatStyle = FlatStyle.Flat;
                btn.FlatAppearance.BorderSize = 2;
                btn.Cursor = Cursors.Hand;
                btn.Size = new Size(315, 56);
                btn.Location = new Point(20, y);
                btn.Click += delegate { SelectPreset(presetKey); };
                leftCard.Controls.Add(btn);
                _presetButtons[presetKey] = btn;
                y += 64;
            }

            Panel sep = new Panel();
            sep.BackColor = ColBorder;
            sep.Size = new Size(315, 1);
            sep.Location = new Point(20, y + 6);
            leftCard.Controls.Add(sep);
            y += 20;

            Label lblStep2 = new Label();
            lblStep2.Text = "2. Put paper in && press Scan";
            lblStep2.Font = new Font("Segoe UI", 13F, FontStyle.Bold);
            lblStep2.ForeColor = ColText;
            lblStep2.AutoSize = true;
            lblStep2.Location = new Point(20, y);
            leftCard.Controls.Add(lblStep2);
            y += 34;

            _btnScan = CreateFlatButton("SCAN PAGE", ColBlue, Color.White, new Font("Segoe UI", 16.5F, FontStyle.Bold), 64);
            _btnScan.Width = 315;
            _btnScan.Location = new Point(20, y);
            _btnScan.Click += delegate { StartScan(); };
            leftCard.Controls.Add(_btnScan);
            y += 74;

            _progressBar = new ProgressBar();
            _progressBar.Size = new Size(315, 14);
            _progressBar.Location = new Point(20, y);
            _progressBar.Style = ProgressBarStyle.Continuous;
            _progressBar.Value = 0;
            leftCard.Controls.Add(_progressBar);
            y += 22;

            _lblScanStatus = new Label();
            _lblScanStatus.Text = "Ready to scan";
            _lblScanStatus.Font = new Font("Segoe UI", 10F);
            _lblScanStatus.ForeColor = ColMuted;
            _lblScanStatus.Size = new Size(315, 40);
            _lblScanStatus.Location = new Point(20, y);
            leftCard.Controls.Add(_lblScanStatus);

            // Spacer between left and right cards
            Panel midGap = new Panel();
            midGap.Dock = DockStyle.Left;
            midGap.Width = 18;
            midGap.BackColor = ColBg;
            body.Controls.Add(midGap);
            midGap.BringToFront();

            // =================================================================
            // RIGHT PANEL (LARGE PAGE PREVIEW & SIMPLE CONTROLS)
            // =================================================================
            Panel rightCard = new Panel();
            rightCard.Dock = DockStyle.Fill;
            rightCard.BackColor = ColCard;
            rightCard.Padding = new Padding(16);
            body.Controls.Add(rightCard);
            rightCard.BringToFront();

            Panel pBar = new Panel();
            pBar.Dock = DockStyle.Top;
            pBar.Height = 52;
            pBar.BackColor = ColCard;
            rightCard.Controls.Add(pBar);

            _btnPrev = CreateFlatButton("< Previous", ColCanvas, ColText, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            _btnPrev.Width = 110;
            _btnPrev.Location = new Point(0, 4);
            _btnPrev.Click += delegate { StepPage(-1); };
            pBar.Controls.Add(_btnPrev);

            _lblPageCounter = new Label();
            _lblPageCounter.Text = "No pages scanned yet";
            _lblPageCounter.Font = new Font("Segoe UI", 12F, FontStyle.Bold);
            _lblPageCounter.ForeColor = ColText;
            _lblPageCounter.AutoSize = true;
            _lblPageCounter.Location = new Point(122, 12);
            pBar.Controls.Add(_lblPageCounter);

            _btnNext = CreateFlatButton("Next >", ColCanvas, ColText, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            _btnNext.Width = 90;
            _btnNext.Location = new Point(300, 4);
            _btnNext.Click += delegate { StepPage(1); };
            pBar.Controls.Add(_btnNext);

            _btnDelete = CreateFlatButton("Delete Page", ColRedLight, ColRed, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            _btnDelete.Width = 115;
            _btnDelete.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            _btnDelete.Location = new Point(pBar.Width - 115, 4);
            _btnDelete.Click += delegate { DeleteCurrentPage(); };
            pBar.Controls.Add(_btnDelete);

            _btnRotate = CreateFlatButton("Turn Page", ColCanvas, ColText, new Font("Segoe UI", 10.5F, FontStyle.Bold), 38);
            _btnRotate.Width = 105;
            _btnRotate.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            _btnRotate.Location = new Point(pBar.Width - 228, 4);
            _btnRotate.Click += delegate { RotateCurrentPage(); };
            pBar.Controls.Add(_btnRotate);

            _previewPanel = new DoubleBufferedPanel();
            _previewPanel.Dock = DockStyle.Fill;
            _previewPanel.BackColor = ColCanvas;
            _previewPanel.Paint += PreviewPanel_Paint;
            _previewPanel.Resize += delegate { _previewPanel.Invalidate(); };
            rightCard.Controls.Add(_previewPanel);
            _previewPanel.BringToFront();
        }

        // =====================================================================
        // UI STATE UPDATES
        // =====================================================================

        private void SelectPreset(string key)
        {
            _selectedPresetKey = key;
            UpdatePresetStyles();
        }

        private void UpdatePresetStyles()
        {
            foreach (KeyValuePair<string, Button> kv in _presetButtons)
            {
                bool active = (kv.Key == _selectedPresetKey);
                kv.Value.BackColor = active ? ColBlueLight : Color.FromArgb(248, 250, 252);
                kv.Value.ForeColor = active ? ColBlueDark : ColText;
                kv.Value.FlatAppearance.BorderColor = active ? ColBlue : ColBorder;
            }
        }

        private void UpdateSaveFolderLabel()
        {
            string name = Path.GetFileName(_saveFolder);
            string parent = Path.GetFileName(Path.GetDirectoryName(_saveFolder));
            string display = string.IsNullOrEmpty(parent) ? _saveFolder : (parent + " > " + name);
            _lblSaveDest.Text = "Saves to: " + display;
        }

        private void UpdateControlsState()
        {
            int count = _pages.Count;
            bool hasPages = count > 0;

            if (hasPages && !_isScanning)
            {
                _btnSave.Enabled = true;
                _btnSave.BackColor = ColGreen;
                _btnSave.Text = string.Format("SAVE DOCUMENT ({0} {1})", count, count == 1 ? "Page" : "Pages");
            }
            else
            {
                _btnSave.Enabled = false;
                _btnSave.BackColor = ColDisabled;
                _btnSave.Text = "SAVE DOCUMENT";
            }

            if (!_isScanning)
            {
                _btnScan.Enabled = true;
                _btnScan.BackColor = ColBlue;
                _btnScan.Text = hasPages ? "SCAN ANOTHER PAGE" : "SCAN PAGE";
            }

            if (hasPages && _currentPageIdx >= 0 && _currentPageIdx < count)
            {
                _lblPageCounter.Text = string.Format("Page {0} of {1}", _currentPageIdx + 1, count);
                _btnPrev.Enabled = _currentPageIdx > 0;
                _btnNext.Enabled = _currentPageIdx < count - 1;
                _btnRotate.Enabled = true;
                _btnDelete.Enabled = true;
            }
            else
            {
                _lblPageCounter.Text = "No pages scanned yet";
                _btnPrev.Enabled = false;
                _btnNext.Enabled = false;
                _btnRotate.Enabled = false;
                _btnDelete.Enabled = false;
            }

            // Keep Next button neatly positioned after page counter label
            _btnNext.Left = _lblPageCounter.Right + 14;
        }

        // =====================================================================
        // SCANNER DISCOVERY & SCANNING
        // =====================================================================

        private void RefreshScanners()
        {
            _lblStatusPill.Text = "  Looking for scanner...  ";
            _lblStatusPill.BackColor = ColCanvas;
            _lblStatusPill.ForeColor = ColText;
            _btnFindScanner.Enabled = false;

            Thread t = new Thread(delegate()
            {
                List<ScannerDeviceInfo> found = WiaScannerBackend.ListScanners();
                this.BeginInvoke((MethodInvoker)delegate()
                {
                    _scanners = found;
                    _selectedScannerIdx = 0;
                    _btnFindScanner.Enabled = true;
                    UpdateScannerStatusPill();
                });
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
        }

        private void UpdateScannerStatusPill()
        {
            if (_scanners.Count > 0 && !_scanners[_selectedScannerIdx].IsVirtual)
            {
                _lblStatusPill.Text = "  Scanner Ready (" + _scanners[_selectedScannerIdx].Name + ")  ";
                _lblStatusPill.BackColor = ColGreenLight;
                _lblStatusPill.ForeColor = ColGreenDark;
            }
            else
            {
                _lblStatusPill.Text = "  Scanner Not Found (Demo Mode)  ";
                _lblStatusPill.BackColor = ColRedLight;
                _lblStatusPill.ForeColor = ColRed;
            }
        }

        private void StartScan()
        {
            if (_isScanning || _scanners.Count == 0) return;

            ScannerDeviceInfo scanner = _scanners[_selectedScannerIdx];
            ScanPreset preset = _presets[0];
            for (int i = 0; i < _presets.Count; i++)
            {
                if (_presets[i].Key == _selectedPresetKey) { preset = _presets[i]; break; }
            }

            int dpi = preset.Dpi;
            int intent = preset.WiaIntent;
            string paper = _paperSizeKey;
            int bright = _brightness;
            int contr = _contrast;

            _isScanning = true;
            _btnScan.Enabled = false;
            _btnScan.BackColor = ColDisabled;
            _btnScan.Text = "SCANNING...";
            _btnSave.Enabled = false;
            _btnSave.BackColor = ColDisabled;
            _progressBar.Style = ProgressBarStyle.Marquee;
            _progressBar.MarqueeAnimationSpeed = 25;
            _lblScanStatus.Text = "Scanning your paper... Please wait a moment.";
            _lblScanStatus.ForeColor = ColBlueDark;

            Thread t = new Thread(delegate()
            {
                try
                {
                    Bitmap img = WiaScannerBackend.Scan(scanner, dpi, intent, paper, bright, contr);
                    this.BeginInvoke((MethodInvoker)delegate()
                    {
                        _isScanning = false;
                        _progressBar.Style = ProgressBarStyle.Continuous;
                        _progressBar.Value = 0;

                        _pages.Add(new ScannedPage { Image = img, Dpi = dpi });
                        _currentPageIdx = _pages.Count - 1;
                        _lblScanStatus.Text = string.Format("Page {0} scanned! Add another page or press SAVE.", _pages.Count);
                        _lblScanStatus.ForeColor = ColGreenDark;
                        UpdateControlsState();
                        _previewPanel.Invalidate();
                    });
                }
                catch (Exception ex)
                {
                    string err = ex.Message;
                    this.BeginInvoke((MethodInvoker)delegate()
                    {
                        _isScanning = false;
                        _progressBar.Style = ProgressBarStyle.Continuous;
                        _progressBar.Value = 0;
                        _lblScanStatus.Text = "Scan did not work. Please check the scanner.";
                        _lblScanStatus.ForeColor = ColRed;
                        UpdateControlsState();
                        MessageBox.Show(
                            "Could not scan the page.\n\n" +
                            "Please check that:\n" +
                            "- The Brother printer/scanner is turned ON\n" +
                            "- The USB cable or Wi-Fi is connected\n\n" +
                            "Details: " + err,
                            "Scanner Problem",
                            MessageBoxButtons.OK,
                            MessageBoxIcon.Error);
                    });
                }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
        }

        // =====================================================================
        // PREVIEW & PAGE ACTIONS
        // =====================================================================

        private void StepPage(int delta)
        {
            int next = _currentPageIdx + delta;
            if (next >= 0 && next < _pages.Count)
            {
                _currentPageIdx = next;
                UpdateControlsState();
                _previewPanel.Invalidate();
            }
        }

        private void RotateCurrentPage()
        {
            if (_currentPageIdx < 0 || _currentPageIdx >= _pages.Count) return;
            _pages[_currentPageIdx].Image.RotateFlip(RotateFlipType.Rotate90FlipNone);
            _previewPanel.Invalidate();
        }

        private void DeleteCurrentPage()
        {
            if (_currentPageIdx < 0 || _currentPageIdx >= _pages.Count) return;
            DialogResult res = MessageBox.Show(
                string.Format("Remove Page {0}?", _currentPageIdx + 1),
                "Delete Page",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Question);
            if (res != DialogResult.Yes) return;

            _pages[_currentPageIdx].Image.Dispose();
            _pages.RemoveAt(_currentPageIdx);
            if (_pages.Count == 0) _currentPageIdx = -1;
            else if (_currentPageIdx >= _pages.Count) _currentPageIdx = _pages.Count - 1;

            UpdateControlsState();
            _previewPanel.Invalidate();
        }

        private void PreviewPanel_Paint(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;

            int cw = _previewPanel.ClientSize.Width;
            int ch = _previewPanel.ClientSize.Height;

            if (_currentPageIdx < 0 || _currentPageIdx >= _pages.Count)
            {
                // Draw big friendly instructions card
                int bw = Math.Min(470, cw - 40);
                int bh = 230;
                int bx = (cw - bw) / 2;
                int by = (ch - bh) / 2;

                using (SolidBrush cardBrush = new SolidBrush(Color.White))
                using (Pen borderPen = new Pen(ColBorder, 2))
                using (Font hFont = new Font("Segoe UI", 16F, FontStyle.Bold))
                using (Font bFont = new Font("Segoe UI", 12F))
                using (SolidBrush textBrush = new SolidBrush(ColText))
                using (SolidBrush mutedBrush = new SolidBrush(ColMuted))
                {
                    g.FillRectangle(cardBrush, bx, by, bw, bh);
                    g.DrawRectangle(borderPen, bx, by, bw, bh);

                    SizeF titleSz = g.MeasureString("How to Scan a Document", hFont);
                    g.DrawString("How to Scan a Document", hFont, textBrush, bx + (bw - titleSz.Width) / 2, by + 26);

                    string steps =
                        "1. Place your paper face-down on the scanner glass.\n\n" +
                        "2. Close the scanner lid.\n\n" +
                        "3. Click the big blue SCAN PAGE button on the left.";
                    g.DrawString(steps, bFont, mutedBrush, new RectangleF(bx + 28, by + 76, bw - 56, bh - 90));
                }
                return;
            }

            Bitmap img = _pages[_currentPageIdx].Image;
            int pad = 28;
            float scale = Math.Min((float)(cw - pad) / img.Width, (float)(ch - pad) / img.Height);
            int nw = Math.Max(1, (int)(img.Width * scale));
            int nh = Math.Max(1, (int)(img.Height * scale));
            int ix = (cw - nw) / 2;
            int iy = (ch - nh) / 2;

            using (SolidBrush shadow = new SolidBrush(Color.FromArgb(148, 163, 184)))
            {
                g.FillRectangle(shadow, ix + 5, iy + 5, nw, nh);
            }
            g.DrawImage(img, ix, iy, nw, nh);
        }

        // =====================================================================
        // ONE-CLICK SAVE & FRIENDLY COMPLETION POPUP
        // =====================================================================

        private void SaveQuickPdf()
        {
            if (_pages.Count == 0) return;

            try { Directory.CreateDirectory(_saveFolder); } catch { _saveFolder = GetDefaultSaveFolder(); }
            string fileName = "Scan_" + DateTime.Now.ToString("yyyy-MM-dd_HH-mm-ss") + ".pdf";
            string filePath = Path.Combine(_saveFolder, fileName);

            try
            {
                SimplePdfWriter.SavePagesAsPdf(_pages, filePath);
                ShowSaveSuccessDialog(filePath, _saveFolder, _pages.Count);
            }
            catch (Exception ex)
            {
                MessageBox.Show("Could not save the document:\n" + ex.Message, "Save Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void ShowSaveSuccessDialog(string filePath, string folder, int pageCount)
        {
            Form dlg = new Form();
            dlg.Text = "Saved!";
            dlg.Size = new Size(450, 320);
            dlg.FormBorderStyle = FormBorderStyle.FixedDialog;
            dlg.MaximizeBox = false;
            dlg.MinimizeBox = false;
            dlg.StartPosition = FormStartPosition.CenterParent;
            dlg.BackColor = ColCard;

            Label lblTitle = new Label();
            lblTitle.Text = "Document Saved!";
            lblTitle.Font = new Font("Segoe UI", 19F, FontStyle.Bold);
            lblTitle.ForeColor = ColGreenDark;
            lblTitle.TextAlign = ContentAlignment.MiddleCenter;
            lblTitle.Size = new Size(410, 40);
            lblTitle.Location = new Point(12, 18);
            dlg.Controls.Add(lblTitle);

            Label lblInfo = new Label();
            lblInfo.Text = string.Format("Saved {0} {1} as:\n{2}", pageCount, pageCount == 1 ? "page" : "pages", Path.GetFileName(filePath));
            lblInfo.Font = new Font("Segoe UI", 10.5F);
            lblInfo.ForeColor = ColMuted;
            lblInfo.TextAlign = ContentAlignment.MiddleCenter;
            lblInfo.Size = new Size(410, 46);
            lblInfo.Location = new Point(12, 62);
            dlg.Controls.Add(lblInfo);

            Button btnOpen = CreateFlatButton("Open Document", ColBlue, Color.White, new Font("Segoe UI", 12F, FontStyle.Bold), 44);
            btnOpen.Size = new Size(360, 44);
            btnOpen.Location = new Point(38, 118);
            btnOpen.Click += delegate
            {
                try { Process.Start(filePath); } catch { }
            };
            dlg.Controls.Add(btnOpen);

            Button btnFolder = CreateFlatButton("Open Saved Folder", ColCanvas, ColText, new Font("Segoe UI", 11F, FontStyle.Bold), 40);
            btnFolder.Size = new Size(360, 40);
            btnFolder.Location = new Point(38, 170);
            btnFolder.Click += delegate
            {
                try { Process.Start("explorer.exe", folder); } catch { }
            };
            dlg.Controls.Add(btnFolder);

            Button btnDone = CreateFlatButton("Done (Start New Scan)", ColGreen, Color.White, new Font("Segoe UI", 12F, FontStyle.Bold), 44);
            btnDone.Size = new Size(360, 44);
            btnDone.Location = new Point(38, 222);
            btnDone.Click += delegate
            {
                for (int i = 0; i < _pages.Count; i++) _pages[i].Image.Dispose();
                _pages.Clear();
                _currentPageIdx = -1;
                _lblScanStatus.Text = "Ready to scan a new document.";
                _lblScanStatus.ForeColor = ColMuted;
                UpdateControlsState();
                _previewPanel.Invalidate();
                dlg.Close();
            };
            dlg.Controls.Add(btnDone);

            dlg.ShowDialog(this);
        }

        // =====================================================================
        // SETTINGS DIALOG (TUCKED AWAY FOR FAMILY SETUP)
        // =====================================================================

        private void OpenSettingsDialog()
        {
            Form dlg = new Form();
            dlg.Text = "Scanner Settings";
            dlg.Size = new Size(460, 430);
            dlg.FormBorderStyle = FormBorderStyle.FixedDialog;
            dlg.MaximizeBox = false;
            dlg.MinimizeBox = false;
            dlg.StartPosition = FormStartPosition.CenterParent;
            dlg.BackColor = ColCard;

            int y = 18;

            Label lblHead = new Label();
            lblHead.Text = "Scanner Settings";
            lblHead.Font = new Font("Segoe UI", 14F, FontStyle.Bold);
            lblHead.ForeColor = ColText;
            lblHead.AutoSize = true;
            lblHead.Location = new Point(22, y);
            dlg.Controls.Add(lblHead);
            y += 38;

            // Scanner Device
            dlg.Controls.Add(new Label { Text = "Scanner Device", Font = new Font("Segoe UI", 9.5F, FontStyle.Bold), ForeColor = ColMuted, AutoSize = true, Location = new Point(22, y) });
            y += 22;
            ComboBox cmbDev = new ComboBox();
            cmbDev.DropDownStyle = ComboBoxStyle.DropDownList;
            cmbDev.Size = new Size(400, 28);
            cmbDev.Location = new Point(22, y);
            for (int i = 0; i < _scanners.Count; i++) cmbDev.Items.Add(_scanners[i].Name);
            if (_scanners.Count > 0) cmbDev.SelectedIndex = _selectedScannerIdx;
            dlg.Controls.Add(cmbDev);
            y += 38;

            // Save Folder
            dlg.Controls.Add(new Label { Text = "Auto-Save Folder", Font = new Font("Segoe UI", 9.5F, FontStyle.Bold), ForeColor = ColMuted, AutoSize = true, Location = new Point(22, y) });
            y += 22;
            TextBox txtFolder = new TextBox { Text = _saveFolder, ReadOnly = true, Size = new Size(305, 26), Location = new Point(22, y) };
            dlg.Controls.Add(txtFolder);
            Button btnBrowse = CreateFlatButton("Change...", ColCanvas, ColText, new Font("Segoe UI", 9F, FontStyle.Bold), 26);
            btnBrowse.Size = new Size(88, 26);
            btnBrowse.Location = new Point(334, y);
            btnBrowse.Click += delegate
            {
                using (FolderBrowserDialog fbd = new FolderBrowserDialog())
                {
                    fbd.SelectedPath = txtFolder.Text;
                    if (fbd.ShowDialog(dlg) == DialogResult.OK) txtFolder.Text = fbd.SelectedPath;
                }
            };
            dlg.Controls.Add(btnBrowse);
            y += 38;

            // Paper Size
            dlg.Controls.Add(new Label { Text = "Paper Size", Font = new Font("Segoe UI", 9.5F, FontStyle.Bold), ForeColor = ColMuted, AutoSize = true, Location = new Point(22, y) });
            y += 22;
            ComboBox cmbPaper = new ComboBox();
            cmbPaper.DropDownStyle = ComboBoxStyle.DropDownList;
            cmbPaper.Size = new Size(400, 28);
            cmbPaper.Location = new Point(22, y);
            foreach (string key in WiaScannerBackend.PaperSizesMm.Keys) cmbPaper.Items.Add(key);
            cmbPaper.SelectedItem = _paperSizeKey;
            dlg.Controls.Add(cmbPaper);
            y += 38;

            // Brightness & Contrast
            dlg.Controls.Add(new Label { Text = "Brightness (-50 to +50)", Font = new Font("Segoe UI", 9.5F, FontStyle.Bold), ForeColor = ColMuted, AutoSize = true, Location = new Point(22, y) });
            TrackBar tbBright = new TrackBar { Minimum = -50, Maximum = 50, Value = _brightness, TickFrequency = 10, Size = new Size(190, 36), Location = new Point(22, y + 20) };
            dlg.Controls.Add(tbBright);

            dlg.Controls.Add(new Label { Text = "Contrast (-50 to +50)", Font = new Font("Segoe UI", 9.5F, FontStyle.Bold), ForeColor = ColMuted, AutoSize = true, Location = new Point(232, y) });
            TrackBar tbContr = new TrackBar { Minimum = -50, Maximum = 50, Value = _contrast, TickFrequency = 10, Size = new Size(190, 36), Location = new Point(232, y + 20) };
            dlg.Controls.Add(tbContr);
            y += 76;

            Button btnApply = CreateFlatButton("Save Settings", ColBlue, Color.White, new Font("Segoe UI", 11F, FontStyle.Bold), 42);
            btnApply.Size = new Size(400, 42);
            btnApply.Location = new Point(22, y);
            btnApply.Click += delegate
            {
                if (cmbDev.SelectedIndex >= 0) _selectedScannerIdx = cmbDev.SelectedIndex;
                _saveFolder = txtFolder.Text;
                if (cmbPaper.SelectedItem != null) _paperSizeKey = cmbPaper.SelectedItem.ToString();
                _brightness = tbBright.Value;
                _contrast = tbContr.Value;
                UpdateScannerStatusPill();
                UpdateSaveFolderLabel();
                dlg.Close();
            };
            dlg.Controls.Add(btnApply);

            dlg.ShowDialog(this);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                for (int i = 0; i < _pages.Count; i++)
                {
                    if (_pages[i].Image != null) _pages[i].Image.Dispose();
                }
                _pages.Clear();
            }
            base.Dispose(disposing);
        }
    }

    public class DoubleBufferedPanel : Panel
    {
        public DoubleBufferedPanel()
        {
            this.DoubleBuffered = true;
            this.ResizeRedraw = true;
        }
    }

    static class Program
    {
        [STAThread]
        static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }
}