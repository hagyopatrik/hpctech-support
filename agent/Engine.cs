using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Threading.Tasks;

namespace HpcTech.Support
{
    /// <summary>
    /// Hosts the HPC Tech installer engine (PowerShell) in-process.
    /// Jobs run one at a time on a single runspace; every message they produce
    /// lands in <see cref="Queue"/> as a Hashtable.
    /// </summary>
    sealed class Engine : IDisposable
    {
        public readonly Hashtable Sync = Hashtable.Synchronized(new Hashtable());
        public readonly ConcurrentQueue<object> Queue = new ConcurrentQueue<object>();
        readonly Runspace runspace;
        readonly string jobsSource;
        bool initialized;

        public Engine(string engineSource, string jobsSource, string catalogJson, string catalogUrl)
        {
            this.jobsSource = jobsSource;
            Sync["Queue"] = Queue;
            Sync["Engine"] = engineSource;
            Sync["CatalogJson"] = catalogJson;
            Sync["CatalogUrl"] = catalogUrl;
            Sync["Busy"] = false;
            Sync["Cancel"] = false;

            runspace = RunspaceFactory.CreateRunspace();
            runspace.ThreadOptions = PSThreadOptions.ReuseThread;
            runspace.Open();
            runspace.SessionStateProxy.SetVariable("sync", Sync);
        }

        public bool Busy => Sync["Busy"] is bool b && b;

        public void Cancel() => Sync["Cancel"] = true;

        /// <summary>Starts a Job-* function. Returns false when another job is running.</summary>
        public bool Start(string job, string mode, Action<Hashtable> setup = null)
        {
            lock (Sync.SyncRoot)
            {
                if (Busy) return false;
                Sync["Busy"] = true;
            }
            Sync["Cancel"] = false;
            Sync["JobMode"] = mode;
            setup?.Invoke(Sync);
            Queue.Enqueue(new Hashtable { { "T", "busy" }, { "Busy", true }, { "Mode", mode } });

            // The first job also loads the engine and the Job-* functions (global scope).
            string body = initialized ? job : jobsSource + "\n" + job;
            initialized = true;
            string script =
                "try {\n" + body + "\n} catch { Write-Out ('[!!] ' + $_.Exception.Message) 'Red' } " +
                "finally { $sync.Busy = $false; Send-UI @{ T = 'finished' } }";

            var ps = PowerShell.Create();
            ps.Runspace = runspace;
            ps.AddScript(script);
            ps.InvocationStateChanged += (s, e) =>
            {
                var st = e.InvocationStateInfo.State;
                if (st != PSInvocationState.Completed && st != PSInvocationState.Failed && st != PSInvocationState.Stopped) return;
                if (st == PSInvocationState.Failed)
                {
                    // Parse errors never reach the script's finally block.
                    Queue.Enqueue(new Hashtable { { "T", "log" }, { "Text", "[!!] " + e.InvocationStateInfo.Reason?.Message }, { "Color", "Red" } });
                    Sync["Busy"] = false;
                    Queue.Enqueue(new Hashtable { { "T", "finished" } });
                }
                Task.Run(() => { try { ps.Dispose(); } catch { } });
            };
            ps.BeginInvoke();
            return true;
        }

        public void Dispose()
        {
            try { runspace.Close(); } catch { }
        }
    }
}
