using System;
using System.Collections.Generic;
using System.IO;
using System.Net.WebSockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace HpcTech.Support
{
    /// <summary>
    /// Outbound WebSocket to the relay. Reconnects with backoff and asks for the
    /// same ID back (resume) after a network drop. Callbacks run on the thread
    /// pool; the window marshals them to the UI thread.
    /// </summary>
    sealed class RelayClient
    {
        readonly Uri uri;
        readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        readonly SemaphoreSlim sendLock = new SemaphoreSlim(1, 1);
        readonly CancellationTokenSource cts = new CancellationTokenSource();
        volatile ClientWebSocket ws;

        public string ResumeId;
        public string Resume;
        public Action<string> OnState;                          // connecting | online | offline
        public Action<Dictionary<string, object>> OnMessage;

        public RelayClient(Uri uri) { this.uri = uri; }

        public void Start() => Task.Run(Loop);

        public void Stop()
        {
            cts.Cancel();
            var sock = ws;
            if (sock == null) return;
            try
            {
                if (sock.State == WebSocketState.Open)
                    sock.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", CancellationToken.None).Wait(2000);
            }
            catch { }
            try { sock.Abort(); } catch { }
        }

        async Task Loop()
        {
            int attempt = 0;
            while (!cts.IsCancellationRequested)
            {
                OnState?.Invoke("connecting");
                using (var sock = new ClientWebSocket())
                {
                    sock.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
                    try
                    {
                        using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(cts.Token))
                        {
                            timeout.CancelAfter(15000);
                            await sock.ConnectAsync(uri, timeout.Token).ConfigureAwait(false);
                        }
                        ws = sock;
                        attempt = 0;
                        await SendAsync(new Dictionary<string, object> {
                            { "t", "hello" }, { "v", 1 }, { "resumeId", ResumeId }, { "resume", Resume }, { "pc", Environment.MachineName }
                        }).ConfigureAwait(false);

                        var buf = new byte[65536];
                        var ms = new MemoryStream();
                        while (sock.State == WebSocketState.Open && !cts.IsCancellationRequested)
                        {
                            var r = await sock.ReceiveAsync(new ArraySegment<byte>(buf), cts.Token).ConfigureAwait(false);
                            if (r.MessageType == WebSocketMessageType.Close) break;
                            ms.Write(buf, 0, r.Count);
                            if (ms.Length > 1 << 20) break;
                            if (!r.EndOfMessage) continue;
                            string text = Encoding.UTF8.GetString(ms.ToArray());
                            ms.SetLength(0);
                            Dictionary<string, object> msg = null;
                            try { msg = json.DeserializeObject(text) as Dictionary<string, object>; } catch { }
                            if (msg != null) OnMessage?.Invoke(msg);
                        }
                    }
                    catch { }
                    ws = null;
                }
                if (cts.IsCancellationRequested) break;
                OnState?.Invoke("offline");
                attempt++;
                try { await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, 2 * attempt)), cts.Token).ConfigureAwait(false); }
                catch { }
            }
        }

        public async Task SendAsync(object obj)
        {
            var sock = ws;
            if (sock == null || sock.State != WebSocketState.Open) return;
            byte[] bytes;
            try { bytes = Encoding.UTF8.GetBytes(json.Serialize(obj)); }
            catch { return; }
            await sendLock.WaitAsync().ConfigureAwait(false);
            try { await sock.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Text, true, CancellationToken.None).ConfigureAwait(false); }
            catch { }
            finally { sendLock.Release(); }
        }

        public void Send(object obj) { var _ = SendAsync(obj); }
    }
}
