using System;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

sealed class Clothesline : Form
{
    [DllImport("user32.dll")]
    static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")]
    static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);

    readonly FlowLayoutPanel strip = new FlowLayoutPanel {
        Dock = DockStyle.Fill, WrapContents = false, AutoScroll = true, Padding = new Padding(6)
    };
    readonly NotifyIcon tray = new NotifyIcon();
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 150 };
    readonly string folder;
    static readonly string recentFolder = Path.Combine(Environment.GetFolderPath(
        Environment.SpecialFolder.LocalApplicationData), "Clothesline", "Recent");
    uint sequence = GetClipboardSequenceNumber();
    int hover;
    bool atEdge;
    string lastCopy;

    [STAThread]
    static void Main(string[] args)
    {
        bool first;
        using (var mutex = new Mutex(true, @"Local\Clothesline", out first))
        {
            if (!first) return;
            Application.EnableVisualStyles();
            using (var app = new Clothesline(args.Contains("--test") ? Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString()) : recentFolder))
            {
                if (args.Contains("--test"))
                {
                    app.Test();
                    return;
                }
                app.Start();
                Application.Run();
            }
        }
    }

    Clothesline(string directory)
    {
        folder = directory;
        Directory.CreateDirectory(folder);
        Text = "Clothesline";
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = Color.FromArgb(32, 34, 39);
        Controls.Add(strip);
        Deactivate += delegate { Hide(); };
        KeyPreview = true;
        KeyDown += (s, e) => { if (e.KeyCode == Keys.Escape) Hide(); };
    }

    void Start()
    {
        var menu = new ContextMenuStrip();
        menu.Items.Add("Show Clothesline", null, delegate { Reveal(); });
        menu.Items.Add("Open recent images", null, delegate { System.Diagnostics.Process.Start(folder); });
        menu.Items.Add("Quit", null, delegate { Application.ExitThread(); });
        tray.Icon = SystemIcons.Application;
        tray.Text = "Clothesline";
        tray.ContextMenuStrip = menu;
        tray.MouseClick += (s, e) => { if (e.Button == MouseButtons.Left) Reveal(); };
        tray.Visible = true;
        bool registered = RegisterHotKey(Handle, 1, 0x4003, (uint)Keys.T);
        timer.Tick += delegate {
            Capture();
            var point = Cursor.Position;
            var screen = Screen.FromPoint(point).Bounds;
            bool edge = point.Y == screen.Top && Math.Abs(point.X - screen.Left - screen.Width / 2) < 100;
            if (!edge) { hover = 0; atEdge = false; }
            else if (!atEdge && ++hover >= 3) { atEdge = true; Reveal(); }
        };
        timer.Start();
        Reveal();
        if (!registered) tray.ShowBalloonTip(5000, Text, "Ctrl+Alt+T is busy. Click the tray icon to open Clothesline.", ToolTipIcon.Info);
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == 0x312 && message.WParam.ToInt32() == 1)
        {
            if (Visible) Hide();
            else Reveal();
        }
        base.WndProc(ref message);
    }

    void Capture()
    {
        uint current = GetClipboardSequenceNumber();
        if (current == sequence) return;
        try
        {
            if (Clipboard.ContainsImage())
            {
                using (var image = Clipboard.GetImage())
                {
                    if (image == null) return;
                    string path = Path.Combine(folder, DateTime.UtcNow.ToString("yyyyMMdd-HHmmss-fffffff") + ".png");
                    image.Save(path, System.Drawing.Imaging.ImageFormat.Png);
                    foreach (var old in Recent().Skip(20)) File.Delete(old);
                    if (Visible) Reveal();
                }
            }
            sequence = current;
        }
        catch (ExternalException) { }
        catch (IOException) { sequence = current; }
        catch (UnauthorizedAccessException) { sequence = current; }
    }

    string[] Recent()
    {
        return Directory.GetFiles(folder, "*.png").OrderByDescending(Path.GetFileName).ToArray();
    }

    void Reveal()
    {
        var area = Screen.FromPoint(Cursor.Position).WorkingArea;
        Bounds = new Rectangle(area.Left, area.Top, area.Width, 160);
        while (strip.Controls.Count > 0)
        {
            var old = strip.Controls[0] as PictureBox;
            if (old != null) old.Image.Dispose();
            strip.Controls[0].Dispose();
        }
        foreach (string path in Recent().Take(20))
        {
            try
            {
                using (var source = Image.FromFile(path))
                {
                    double scale = Math.Min(180.0 / source.Width, 118.0 / source.Height);
                    var tile = new PictureBox {
                        Width = 180, Height = 118, SizeMode = PictureBoxSizeMode.Zoom,
                        Image = source.GetThumbnailImage(Math.Max(1, (int)(scale * source.Width)), Math.Max(1, (int)(scale * source.Height)), null, IntPtr.Zero),
                        Cursor = Cursors.Hand, AccessibleName = Path.GetFileName(path)
                    };
                    Point start = Point.Empty;
                    tile.MouseDown += (s, e) => { start = e.Location; };
                    tile.MouseMove += (s, e) => {
                        if (e.Button != MouseButtons.Left || start.IsEmpty) return;
                        if (Math.Abs(start.X - e.X) + Math.Abs(start.Y - e.Y) < 6) return;
                        start = Point.Empty;
                        tile.DoDragDrop(new DataObject(DataFormats.FileDrop, new string[] { path }), DragDropEffects.Copy);
                        Hide();
                    };
                    tile.MouseUp += (s, e) => {
                        if (e.Button == MouseButtons.Left && !start.IsEmpty) Copy(path);
                    };
                    strip.Controls.Add(tile);
                }
            }
            catch (IOException) { }
            catch (OutOfMemoryException) { }
            catch (ArgumentException) { }
        }
        if (strip.Controls.Count == 0)
            strip.Controls.Add(new Label { ForeColor = Color.White, AutoSize = true, Padding = new Padding(16),
                Text = "Press Win + Shift + S to snip. Clothesline saves the last 20 images you copy on this PC.\nOpen with Ctrl + Alt + T. Click to copy or drag into another app." });
        Show();
        Activate();
    }

    void Copy(string path)
    {
        try
        {
            using (var image = Image.FromFile(path)) Clipboard.SetImage(image);
            sequence = GetClipboardSequenceNumber();
            lastCopy = path;
            Hide();
        }
        catch (ExternalException) { MessageBox.Show("Clipboard busy. Try again.", Text); }
        catch (IOException) { Reveal(); }
    }

    void Test()
    {
        Start();
        using (var sample = new Bitmap(120, 70))
        {
            using (var canvas = Graphics.FromImage(sample)) canvas.Clear(Color.Red);
            Clipboard.SetImage(sample);
        }
        Capture();
        if (!(strip.Controls[0] is PictureBox)) throw new Exception("Missing thumbnail");
        Clipboard.Clear();
        Copy(Recent()[0]);
        using (var result = (Bitmap)Clipboard.GetImage())
            if (Visible || result.GetPixel(10, 10).R != 255 || lastCopy == null) throw new Exception("Copy failed");
        Reveal();
        if (!Visible) throw new Exception("Reopen failed");
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { timer.Dispose(); tray.Dispose(); }
        base.Dispose(disposing);
    }
}
