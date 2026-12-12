using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace HpcTech.Support
{
    /// <summary>
    /// The customer window: shows ID + password, the connection state and the
    /// live log. Owns the relay connection and the engine; every technician
    /// command is checked against a whitelist here before anything runs.
    /// </summary>
    sealed class SupportWindow
    {
        static readonly HashSet<string> Commands = new HashSet<string> { "install", "uninstall", "tweaks", "update", "refresh", "cancel", "health", "drivers", "driverinstall", "startup", "startupoff", "startupon", "cleanup" };
        const string PasswordChars = "abcdefghjkmnpqrstuvwxyz23456789";

        public readonly Window Window;
        readonly TextBlock idText, pwText, connText, statusText;
        readonly Ellipse dot;
        readonly RichTextBox logBox;
        readonly Paragraph logPara;
        readonly ProgressBar progress;
        readonly Dispatcher ui;

        readonly Engine engine;
        readonly RelayClient relay;
        readonly DispatcherTimer timer;
        readonly StreamWriter logWriter;

        string id, password;
        readonly Uri relayUri;
        readonly Image qrImage;
        bool techOn;
        int fails;
        Hashtable info, lastReady;
        bool closing;

        static Brush B(string hex) => (Brush)new BrushConverter().ConvertFromString(hex);
        static readonly Brush Mint = B("#5FD4A3"), Amber = B("#E5B567"), Danger = B("#E89090"), Muted = B("#8FA3A8");
        static readonly Dictionary<string, Brush> LogBrushes = new Dictionary<string, Brush>
        {
            { "Gray", B("#B8C4C7") }, { "DarkGray", B("#6E8287") }, { "White", B("#E8EEEF") }, { "Green", B("#5FD4A3") },
            { "Cyan", B("#8FD9E8") }, { "Yellow", B("#E5B567") }, { "Red", B("#E89090") }, { "Magenta", B("#D7A1E0") }
        };

        public SupportWindow(Options opt)
        {
            Window = (Window)XamlReader.Parse(Program.Resource("Window.xaml"));
            ui = Window.Dispatcher;
            idText = (TextBlock)Window.FindName("IdText");
            pwText = (TextBlock)Window.FindName("PwText");
            qrImage = Window.FindName("QrImage") as Image;
            relayUri = opt.Relay;
            connText = (TextBlock)Window.FindName("ConnText");
            statusText = (TextBlock)Window.FindName("StatusText");
            dot = (Ellipse)Window.FindName("Dot");
            logBox = (RichTextBox)Window.FindName("LogBox");
            logPara = (Paragraph)logBox.Document.Blocks.FirstBlock;
            progress = (ProgressBar)Window.FindName("Progress");
            ((Button)Window.FindName("BtnClose")).Click += (s, e) => Window.Close();

            try
            {
                var path = System.IO.Path.Combine(System.IO.Path.GetTempPath(), $"hpctech-tavsegitseg_{DateTime.Now:yyyyMMdd_HHmmss}.log");
                logWriter = new StreamWriter(path, true) { AutoFlush = true };
            }
            catch { }
            try
            {
                using (var ico = System.Drawing.Icon.ExtractAssociatedIcon(System.Reflection.Assembly.GetExecutingAssembly().Location))
                    Window.Icon = Imaging.CreateBitmapSourceFromHIcon(ico.Handle, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
            }
            catch { }

            password = NewPassword();
            pwText.Text = password;

            engine = new Engine(Program.Resource("engine.ps1"), Program.Resource("jobs.ps1"), Program.Resource("apps.json"), opt.CatalogUrl);
            relay = new RelayClient(opt.Relay)
            {
                OnState = s => ui.BeginInvoke(new Action(() => OnState(s))),
                OnMessage = m => ui.BeginInvoke(new Action(() => OnRelay(m)))
            };

            timer = new DispatcherTimer(DispatcherPriority.Background, ui) { Interval = TimeSpan.FromMilliseconds(100) };
            timer.Tick += (s, e) => DrainEngine();

            Window.SourceInitialized += (s, e) => DarkTitleBar();
            Window.Loaded += (s, e) =>
            {
                timer.Start();
                relay.Start();
                engine.Start("Job-Startup", "startup");
            };
            Window.Closing += OnClosing;
        }

        // ---------------- relay ----------------

        void OnState(string state)
        {
            switch (state)
            {
                case "connecting": SetConn(Amber, "Kapcsolódás a szerverhez…"); break;
                case "offline":
                    if (techOn) { techOn = false; Log("A munkatárs kapcsolata megszakadt.", "Yellow"); }
                    SetConn(Danger, "Nincs internetkapcsolat a szerverrel – újrapróbálkozás…");
                    break;
            }
        }

        void OnRelay(Dictionary<string, object> m)
        {
            string t = Str(m, "t");
            switch (t)
            {
                case "registered":
                    id = Str(m, "id");
                    relay.ResumeId = id;
                    relay.Resume = Str(m, "resume");
                    idText.Text = id.Length == 9 ? $"{id.Substring(0, 3)} {id.Substring(3, 3)} {id.Substring(6, 3)}" : id;
                    UpdateQr();
                    SetConn(Muted, "Várakozás a munkatársra");
                    return;

                case "tech-join":
                    if (techOn) { relay.Send(new Dictionary<string, object> { { "t", "join-result" }, { "ok", false }, { "reason", "busy" } }); return; }
                    if (string.Equals(Str(m, "password").Trim(), password, StringComparison.OrdinalIgnoreCase))
                    {
                        fails = 0;
                        relay.Send(new Dictionary<string, object> { { "t", "join-result" }, { "ok", true } });
                        techOn = true;
                        techAi = Str(m, "by") == "ai";
                        if (techAi)
                        {
                            SetConn(Mint, "A HPC Tech AI asszisztense csatlakozott");
                            Log("A HPC Tech AI asszisztense csatlakozott (Patrik megbízásából).", "Green");
                        }
                        else
                        {
                            SetConn(Mint, "A HPC Tech munkatársa csatlakozott");
                            Log("A HPC Tech munkatársa csatlakozott.", "Green");
                        }
                        if (info != null) SendInfo();
                        if (lastReady != null) relay.Send(Program.Plain(lastReady));
                        if (engine.Busy) relay.Send(new Dictionary<string, object> { { "T", "busy" }, { "Busy", true }, { "Mode", Convert.ToString(engine.Sync["JobMode"]) } });
                    }
                    else
                    {
                        relay.Send(new Dictionary<string, object> { { "t", "join-result" }, { "ok", false }, { "reason", "password" } });
                        Log("Hibás jelszóval próbáltak csatlakozni.", "Yellow");
                        if (++fails >= 5)
                        {
                            fails = 0;
                            password = NewPassword();
                            pwText.Text = password;
                            UpdateQr();
                            Log("Túl sok hibás próbálkozás – új jelszó készült.", "Yellow");
                        }
                    }
                    return;

                case "tech-left":
                    if (!techOn) return;
                    techOn = false;
                    SetConn(Muted, "Várakozás a munkatársra");
                    Log(techAi ? "Az AI asszisztens lecsatlakozott." : "A munkatárs lecsatlakozott.", "Yellow");
                    return;
            }

            if (techOn && Commands.Contains(t)) RunCommand(t, m);
        }

        void RunCommand(string t, Dictionary<string, object> m)
        {
            if (t == "cancel")
            {
                if (engine.Busy) { engine.Cancel(); Log(Who + ": megszakítás az aktuális lépés után.", "Cyan"); }
                return;
            }
            if (engine.Busy) { ToTech(new Hashtable { { "T", "error" }, { "Text", "Már fut egy művelet." } }); return; }

            var ids = (m.TryGetValue("ids", out var raw) && raw is IEnumerable<object> list ? list : Enumerable.Empty<object>())
                .OfType<string>().Where(x => x.Length > 0 && x.Length <= 120).Take(200).ToArray();

            switch (t)
            {
                case "install":
                case "uninstall":
                    if (ids.Length == 0) return;
                    Log(Who + (t == "install" ? ": telepítés – " : ": eltávolítás – ") + string.Join(", ", ids), "Cyan");
                    engine.Start("Job-Apps", t, s => s["JobIds"] = ids);
                    break;
                case "tweaks":
                    if (ids.Length == 0) return;
                    Log(Who + ": rendszerbeállítások alkalmazása", "Cyan");
                    engine.Start("Job-Tweaks", "tweaks", s => s["JobTweaks"] = ids);
                    break;
                case "update":
                    Log(Who + ": összes program frissítése", "Cyan");
                    engine.Start("Job-Update", "update");
                    break;
                case "refresh":
                    engine.Start("Job-Refresh", "startup");
                    break;
                case "health":
                    Log(Who + ": gépállapot felmérése (csak lekérdezés)", "Cyan");
                    engine.Start("Job-Health", "health");
                    break;
                case "drivers":
                    Log(Who + ": illesztőprogram-frissítések keresése (csak lekérdezés)", "Cyan");
                    engine.Start("Job-DriverScan", "drivers");
                    break;
                case "startup":
                    Log(Who + ": automatikusan induló programok lekérdezése", "Cyan");
                    engine.Start("Job-StartupList", "startup");
                    break;
                case "startupoff":
                case "startupon":
                    if (ids.Length == 0) return;
                    Log(Who + (t == "startupoff" ? ": automatikus indulás kikapcsolása – " : ": automatikus indulás bekapcsolása – ")
                        + string.Join(", ", ids.Select(x => x.Split('|').Last())), "Cyan");
                    engine.Start(t == "startupoff" ? "Job-StartupOff" : "Job-StartupOn", t, s => s["JobIds"] = ids);
                    break;
                case "cleanup":
                    Log(Who + ": ideiglenes fájlok takarítása", "Cyan");
                    engine.Start("Job-Cleanup", "cleanup");
                    break;
                case "driverinstall":
                    if (ids.Length == 0) return;
                    Log($"{Who}: {ids.Length} illesztőprogram/BIOS frissítés telepítése", "Cyan");
                    engine.Start("Job-DriverInstall", "driverinstall", s => s["JobIds"] = ids);
                    break;
            }
        }

        // QR code for the technician's phone: opens the console and connects after login.
        // ID and password travel in the URL fragment (#...), which browsers never send to the server.
        void UpdateQr()
        {
            if (qrImage == null || string.IsNullOrEmpty(id) || string.IsNullOrEmpty(password)) return;
            try
            {
                string scheme = relayUri.Scheme == "ws" ? "http" : "https";
                string host = relayUri.IsDefaultPort ? relayUri.Host : relayUri.Host + ":" + relayUri.Port;
                bool[,] m = QrCode.Encode($"{scheme}://{host}/#c={id}.{password}");
                int n = m.GetLength(0);
                const int q = 2;
                var dark = new GeometryGroup { FillRule = FillRule.Nonzero };
                for (int y = 0; y < n; y++)
                    for (int x = 0; x < n; x++)
                        if (m[y, x]) dark.Children.Add(new RectangleGeometry(new Rect(x + q, y + q, 1, 1)));
                var dg = new DrawingGroup();
                dg.Children.Add(new GeometryDrawing(Brushes.White, null, new RectangleGeometry(new Rect(0, 0, n + 2 * q, n + 2 * q))));
                dg.Children.Add(new GeometryDrawing(Brushes.Black, null, dark));
                var img = new DrawingImage(dg);
                img.Freeze();
                qrImage.Source = img;
            }
            catch { qrImage.Source = null; }
        }

        bool techAi;
        string Who => techAi ? "AI asszisztens" : "Munkatárs";

        void SendInfo()
        {
            var d = (Dictionary<string, object>)Program.Plain(info);
            d["Busy"] = engine.Busy;
            relay.Send(d);
        }

        void ToTech(object msg)
        {
            if (techOn) relay.Send(msg is Hashtable ? Program.Plain(msg) : msg);
        }

        // ---------------- engine messages ----------------

        void DrainEngine()
        {
            int n = 0;
            while (n++ < 300 && engine.Queue.TryDequeue(out var obj))
            {
                if (!(obj is Hashtable msg)) continue;
                string t = Convert.ToString(msg["T"]);
                try { OnEngine(t, msg); } catch { }
                if (t == "info") { info = msg; if (techOn) SendInfo(); continue; }
                if (t == "ready") lastReady = msg;
                ToTech(msg);
            }
        }

        void OnEngine(string t, Hashtable m)
        {
            switch (t)
            {
                case "log": Log(Convert.ToString(m["Text"]), Convert.ToString(m["Color"])); break;
                case "busy":
                    progress.Visibility = Visibility.Visible;
                    progress.Value = 0;
                    break;
                case "progress":
                    int done = Convert.ToInt32(m["Done"]), total = Math.Max(1, Convert.ToInt32(m["Total"]));
                    progress.Maximum = total;
                    progress.Value = done;
                    statusText.Text = $"{done + 1}/{total}  ·  {m["Name"]}";
                    break;
                case "ready":
                    if (!engine.Busy) statusText.Text = "Kész. winget " + m["Version"];
                    break;
                case "health":
                    statusText.Text = "Gépállapot-felmérés kész.";
                    break;
                case "drivers":
                    statusText.Text = "Illesztőprogram-keresés kész.";
                    break;
                case "cleanup":
                    statusText.Text = "Takarítás kész.";
                    break;
                case "fatal":
                    statusText.Text = "A winget nem érhető el ezen a gépen.";
                    break;
                case "done":
                    var results = (m["Results"] as IEnumerable)?.Cast<object>().Select(Program.Plain).OfType<Dictionary<string, object>>().ToList()
                                  ?? new List<Dictionary<string, object>>();
                    int ok = results.Count(r => new[] { "OK", "Already", "Reboot" }.Contains(Convert.ToString(r["Status"])));
                    int fail = results.Count(r => Convert.ToString(r["Status"]) == "Failed");
                    statusText.Text = $"Kész: {ok} sikeres, {fail} hiba.";
                    progress.Value = progress.Maximum;
                    break;
                case "finished":
                    progress.Visibility = Visibility.Collapsed;
                    break;
            }
        }

        // ---------------- helpers ----------------

        void SetConn(Brush color, string text)
        {
            dot.Fill = color;
            connText.Text = text;
        }

        void Log(string text, string color)
        {
            if (!LogBrushes.TryGetValue(color ?? "Gray", out var brush)) brush = LogBrushes["Gray"];
            logPara.Inlines.Add(new Run(text ?? "") { Foreground = brush });
            logPara.Inlines.Add(new LineBreak());
            while (logPara.Inlines.Count > 6000) logPara.Inlines.Remove(logPara.Inlines.FirstInline);
            logBox.ScrollToEnd();
            try { logWriter?.WriteLine(text); } catch { }
        }

        static string Str(Dictionary<string, object> m, string key) =>
            m.TryGetValue(key, out var v) && v != null ? Convert.ToString(v) : "";

        static string NewPassword()
        {
            var chars = new char[6];
            using (var rng = new RNGCryptoServiceProvider())
            {
                var b = new byte[1];
                for (int i = 0; i < chars.Length;)
                {
                    rng.GetBytes(b);
                    if (b[0] >= 248) continue;               // 248 = 8 * 31, keeps it unbiased
                    chars[i++] = PasswordChars[b[0] % PasswordChars.Length];
                }
            }
            return new string(chars);
        }

        void OnClosing(object sender, System.ComponentModel.CancelEventArgs e)
        {
            if (closing) return;
            if (techOn && engine.Busy &&
                MessageBox.Show(Window, "A munkatárs még dolgozik. Biztosan bontja a kapcsolatot?", "HPC Tech",
                                MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
            {
                e.Cancel = true;
                return;
            }
            closing = true;
            timer.Stop();
            engine.Cancel();
            relay.Stop();
            try { logWriter?.Dispose(); } catch { }
        }

        [DllImport("dwmapi.dll")]
        static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

        void DarkTitleBar()
        {
            try
            {
                var h = new WindowInteropHelper(Window).Handle;
                int on = 1; DwmSetWindowAttribute(h, 20, ref on, 4);           // dark title bar
                int color = 0x001E1A11; DwmSetWindowAttribute(h, 35, ref color, 4); // caption #111A1E (Win 11)
            }
            catch { }
        }
    }
}
