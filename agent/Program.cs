using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Net;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Markup;

namespace HpcTech.Support
{
    sealed class Options
    {
        public Uri Relay = new Uri("wss://support.hpctech.hu/agent");
        public string CatalogUrl = "https://raw.githubusercontent.com/hagyopatrik/hpctech-installer/main/apps.json";
        public bool SelfTest;
        public bool RelayGiven;
        public string Out;

        public static Options Parse(string[] args)
        {
            var o = new Options();
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i].ToLowerInvariant();
                string next = i + 1 < args.Length ? args[i + 1] : null;
                if (a == "--selftest") o.SelfTest = true;
                else if (a == "--relay" && next != null && (next.StartsWith("ws://") || next.StartsWith("wss://"))) { o.Relay = new Uri(next); o.RelayGiven = true; i++; }
                else if (a == "--out" && next != null) { o.Out = next; i++; }
                else if (a == "--catalog" && next != null) { o.CatalogUrl = next; i++; }
            }
            return o;
        }
    }

    static class Program
    {
        public static string Resource(string name)
        {
            using (var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
            using (var r = new StreamReader(s, Encoding.UTF8))
                return r.ReadToEnd();
        }

        /// <summary>Hashtables / PSObjects from PowerShell -> plain dictionaries/lists for JSON.</summary>
        public static object Plain(object v, int depth = 0)
        {
            if (v == null || depth > 8) return null;
            if (v is PSObject pso)
            {
                if (pso.BaseObject is PSCustomObject)
                {
                    var d = new Dictionary<string, object>();
                    foreach (var p in pso.Properties) d[p.Name] = Plain(p.Value, depth + 1);
                    return d;
                }
                v = pso.BaseObject;
            }
            if (v is string || v is bool || v is int || v is long || v is double || v is decimal) return v;
            if (v is IDictionary dict)
            {
                var d = new Dictionary<string, object>();
                foreach (DictionaryEntry e in dict) d[Convert.ToString(e.Key)] = Plain(e.Value, depth + 1);
                return d;
            }
            if (v is IEnumerable en)
            {
                var l = new List<object>();
                foreach (var x in en) l.Add(Plain(x, depth + 1));
                return l;
            }
            if (v.GetType().IsPrimitive) return Convert.ToDouble(v);
            return v.ToString();
        }

        [STAThread]
        static int Main(string[] args)
        {
            try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }
            var opt = Options.Parse(args);
            if (opt.SelfTest)
            {
                // Hard stop: the PowerShell runspace thread is a foreground thread and
                // must never keep the process (or a CI job) alive.
                var watchdog = new Thread(() =>
                {
                    Thread.Sleep(TimeSpan.FromMinutes(4));
                    try { if (opt.Out != null) File.WriteAllText(opt.Out, "{\"ok\":false,\"error\":\"timeout\"}", Encoding.UTF8); } catch { }
                    Environment.Exit(2);
                }) { IsBackground = true };
                watchdog.Start();
                Environment.Exit(SelfTest(opt));
            }

            var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
            app.DispatcherUnhandledException += (s, e) =>
            {
                MessageBox.Show("Váratlan hiba: " + e.Exception.Message, "HPC Tech", MessageBoxButton.OK, MessageBoxImage.Error);
                e.Handled = true;
            };
            var ui = new SupportWindow(opt);
            int code = app.Run(ui.Window);
            // the engine's runspace thread would otherwise keep the process alive in the background
            Environment.Exit(code);
            return code;
        }

        /// <summary>
        /// CI check on a real Windows runner: XAML, engine load, app list, tweaks,
        /// and (optionally) registration with the relay. Writes JSON to --out.
        /// </summary>
        static int SelfTest(Options opt)
        {
            var result = new Dictionary<string, object>();
            bool ok = true;
            try
            {
                var w = (Window)XamlReader.Parse(Resource("Window.xaml"));
                foreach (var n in new[] { "IdText", "PwText", "Dot", "ConnText", "LogBox", "StatusText", "Progress", "BtnClose" })
                    if (w.FindName(n) == null) { ok = false; result["xamlMissing_" + n] = true; }
                result["xaml"] = true;
            }
            catch (Exception ex) { ok = false; result["xaml"] = ex.Message; }

            try
            {
                var engine = new Engine(Resource("engine.ps1"), Resource("jobs.ps1"), Resource("apps.json"), opt.CatalogUrl);
                engine.Start("Job-SelfTest", "selftest");
                var deadline = DateTime.UtcNow.AddMinutes(2);
                var logs = new List<string>();
                bool finished = false;
                while (!finished && DateTime.UtcNow < deadline)
                {
                    while (engine.Queue.TryDequeue(out var m))
                    {
                        var h = (Hashtable)m;
                        var t = Convert.ToString(h["T"]);
                        if (t == "selftest") result["engine"] = Plain(h);
                        if (t == "log") logs.Add(Convert.ToString(h["Text"]));
                        if (t == "finished") finished = true;
                    }
                    Thread.Sleep(100);
                }
                result["engineLog"] = logs;
                if (!(result.TryGetValue("engine", out var e) && e is Dictionary<string, object> ed
                      && Convert.ToInt32(ed["Apps"]) > 0 && Convert.ToInt32(ed["Health"]) > 0 && Convert.ToInt32(ed["Startup"]) >= 0
                      && ((List<object>)ed["Missing"]).Count == 0)) ok = false;
            }
            catch (Exception ex) { ok = false; result["engine"] = ex.ToString(); }

            if (opt.RelayGiven)
            {
                try
                {
                    string id = null;
                    var done = new ManualResetEventSlim();
                    var relay = new RelayClient(opt.Relay)
                    {
                        OnMessage = m => { if (Convert.ToString(m["t"]) == "registered") { id = Convert.ToString(m["id"]); done.Set(); } }
                    };
                    relay.Start();
                    done.Wait(TimeSpan.FromSeconds(20));
                    relay.Stop();
                    result["relayId"] = id;
                    if (id == null || id.Length != 9) ok = false;
                }
                catch (Exception ex) { ok = false; result["relay"] = ex.Message; }
            }

            result["ok"] = ok;
            var text = new System.Web.Script.Serialization.JavaScriptSerializer().Serialize(result);
            if (opt.Out != null) File.WriteAllText(opt.Out, text, Encoding.UTF8);
            return ok ? 0 : 1;
        }
    }
}
