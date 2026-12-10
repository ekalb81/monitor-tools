using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

internal static class WorkerClientTests
{
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

    private static int Main(string[] args)
    {
        try
        {
            TestPriorityAndCoalescing();
            TestDistinctListFlagCoalescing();
            TestTimeoutDoesNotReplay();
            TestCrashCancelsQueuedRequests();
            TestWorkerFailurePreservesPayload();
            TestWorkerStartUsesRequestTimeout();
            TestOversizedRequestRejectedBeforeStart();
            TestDeadIdleWorkerIsReplaced();
            TestSplitCrlfAcrossReadBoundary();
            TestTruncatedMidLineEofPreservesErrorText();
            bool utf8Console = args.Length == 3 && args[2] == "--utf8-console";
            if ((args.Length == 2 || utf8Console) && args[0] == "--transport") TestProductionTransport(args[1], utf8Console);
            Console.WriteLine("PASS: persistent worker priority, scan coalescing, timeout, crash recovery, idle-exit replacement, and no replay" +
                (utf8Console ? " (UTF-8 parent console)" : ""));
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
            return 1;
        }
    }

    private static void TestProductionTransport(string root, bool utf8Console)
    {
        // Process.Start writes Console.InputEncoding's preamble into a redirected stdin pipe.
        // Under code page 65001 that is a UTF-8 BOM ahead of the first request frame.
        if (utf8Console)
            Assert(Console.InputEncoding.CodePage == 65001 && Console.InputEncoding.GetPreamble().Length == 3,
                "The UTF-8 console transport run must start with a BOM-emitting console input encoding.");
        using (WorkerClient client = new WorkerClient(root))
        {
            string payload = client.InvokeAsync(Request("ping"), 3000).GetAwaiter().GetResult();
            Assert(payload.Contains("--parent ") && payload.Contains(" --parent-start "), "Production transport must send parent identity arguments.");
            Assert(payload.Contains("påss-✓"), "Production transport must preserve UTF-8 request and response data.");
            ExpectFailure<System.IO.InvalidDataException>(client.InvokeAsync(Request("oversized"), 5000),
                "Production transport must reject an oversized response while reading it.");
            string splitPayload = client.InvokeAsync(Request("split-crlf"), 3000).GetAwaiter().GetResult();
            Assert(splitPayload.Length > 4000, "Production transport must receive responses split across a 4096-char CRLF boundary.");
            InvalidOperationException eofError = ExpectFailure<InvalidOperationException>(client.InvokeAsync(Request("eof"), 3000),
                "Production transport must fail with InvalidOperationException on truncated mid-line EOF.");
            Assert(eofError.Message.Contains("closed unexpectedly") && eofError.Message.Contains("stub stderr crash detail"),
                "Truncated mid-line EOF over production transport must report unexpected close and preserve stderr ErrorText. Actual: " + eofError.Message);
            string recovered = client.InvokeAsync(Request("ping"), 3000).GetAwaiter().GetResult();
            Assert(recovered.Contains("påss-✓"), "Production transport must recover with a fresh worker after truncated EOF.");
        }
    }

    private static void TestPriorityAndCoalescing()
    {
        FakeConnection connection = new FakeConnection();
        FakeFactory factory = new FakeFactory(connection);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> first = client.InvokeAsync(Request("diagnostics"), 3000);
            connection.WaitForWrites(1);
            Task<string> scanOne = client.InvokeAsync(Request("list"), 3000);
            Task<string> scanTwo = client.InvokeAsync(Request("list"), 3000);
            Task<string> profile = client.InvokeAsync(Request("profile"), 3000);
            Assert(Object.ReferenceEquals(scanOne, scanTwo), "Queued list requests must coalesce.");

            connection.Complete(0, true, "first", null);
            connection.WaitForWrites(2);
            Assert(connection.ActionAt(1) == "profile", "Profiles must run before queued background requests.");
            connection.Complete(1, true, "profile", null);
            connection.WaitForWrites(3);
            Assert(connection.ActionAt(2) == "list", "The coalesced list request must run after the profile.");
            connection.Complete(2, true, "scan", null);
            Task.WaitAll(first, scanOne, scanTwo, profile);
            Assert(connection.WriteCount == 3, "Two queued scans must produce one worker request.");
        }
    }

    private static void TestDistinctListFlagCoalescing()
    {
        FakeConnection connection = new FakeConnection();
        FakeConnection restarted = new FakeConnection();
        FakeFactory factory = new FakeFactory(connection, restarted);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> active = client.InvokeAsync(Request("diagnostics"), 3000);
            connection.WaitForWrites(1);

            Task<string> defaultOne = client.InvokeAsync(Request("list"), 3000);
            Task<string> defaultTwo = client.InvokeAsync(ListRequest(false, false), 3000);
            Task<string> capsOne = client.InvokeAsync(ListRequest(true, false), 3000);
            Task<string> capsTwo = client.InvokeAsync(ListRequest(true, false), 3000);
            Task<string> inputOne = client.InvokeAsync(ListRequest(false, true), 3000);
            Task<string> bothOne = client.InvokeAsync(ListRequest(true, true), 3000);
            Task<string> bothTwo = client.InvokeAsync(ListRequest(true, true), 3000);

            Assert(Object.ReferenceEquals(defaultOne, defaultTwo), "Default list and explicit false/false list must coalesce.");
            Assert(Object.ReferenceEquals(capsOne, capsTwo), "Matching includeCapabilities list requests must coalesce.");
            Assert(Object.ReferenceEquals(bothOne, bothTwo), "Matching includeCapabilities+includeCurrentInput list requests must coalesce.");
            Assert(!Object.ReferenceEquals(defaultOne, capsOne), "Default list and includeCapabilities=true must not coalesce.");
            Assert(!Object.ReferenceEquals(defaultOne, inputOne), "Default list and includeCurrentInput=true must not coalesce.");
            Assert(!Object.ReferenceEquals(capsOne, inputOne), "includeCapabilities=true and includeCurrentInput=true must not coalesce.");
            Assert(!Object.ReferenceEquals(capsOne, bothOne), "includeCapabilities=true and both=true must not coalesce.");

            connection.Complete(0, true, "diag", null);
            connection.WaitForWrites(2);
            connection.Complete(1, true, "default-scan", null);
            connection.WaitForWrites(3);
            connection.Complete(2, true, "caps-scan", null);
            connection.WaitForWrites(4);
            connection.Complete(3, true, "input-scan", null);
            connection.WaitForWrites(5);
            connection.Complete(4, true, "both-scan", null);
            Assert(connection.WriteCount == 5, "Distinct list flag combinations must each dispatch once.");
            Task.WaitAll(active, defaultOne, defaultTwo, capsOne, capsTwo, inputOne, bothOne, bothTwo);

            Assert(defaultOne.Result == "default-scan" && defaultTwo.Result == "default-scan", "Coalesced default scans must share result.");
            Assert(capsOne.Result == "caps-scan" && capsTwo.Result == "caps-scan", "Coalesced caps scans must share result.");
            Assert(inputOne.Result == "input-scan", "Input scan must keep its own result.");
            Assert(bothOne.Result == "both-scan" && bothTwo.Result == "both-scan", "Coalesced both scans must share result.");

            // FailQueued must clear pending list entries so subsequent requests start fresh.
            Task<string> crashing = client.InvokeAsync(Request("diagnostics"), 3000);
            connection.WaitForWrites(6);
            Task<string> queuedCaps = client.InvokeAsync(ListRequest(true, false), 3000);
            connection.CompleteEof(5);
            ExpectFailure<InvalidOperationException>(crashing, "Active request must fail on worker EOF.");
            ExpectFailure<InvalidOperationException>(queuedCaps, "Queued list request must fail when worker crashes.");

            Task<string> freshCaps = client.InvokeAsync(ListRequest(true, false), 3000);
            Assert(!Object.ReferenceEquals(queuedCaps, freshCaps), "FailQueued must clear pending list coalescing slots.");
            restarted.WaitForWrites(1);
            restarted.Complete(0, true, "fresh-caps", null);
            Assert(freshCaps.GetAwaiter().GetResult() == "fresh-caps", "Fresh list request after failure must run on new worker.");
        }
    }

    private static void TestTimeoutDoesNotReplay()
    {
        FakeConnection timedOut = new FakeConnection();
        FakeConnection restarted = new FakeConnection();
        FakeFactory factory = new FakeFactory(timedOut, restarted);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> request = client.InvokeAsync(Request("profile"), 75);
            timedOut.WaitForWrites(1);
            ExpectFailure<TimeoutException>(request, "A timed-out profile must report an indeterminate result.");
            Assert(timedOut.Killed, "A timed-out worker must be killed.");
            Assert(timedOut.WriteCount == 1, "A timed-out profile must not be replayed.");

            Task<string> next = client.InvokeAsync(Request("ping"), 3000);
            restarted.WaitForWrites(1);
            restarted.Complete(0, true, "pong", null);
            Assert(next.GetAwaiter().GetResult() == "pong", "The next explicit request must start a fresh worker.");
            Assert(factory.StartCount == 2, "Exactly one replacement worker should start.");
        }
    }

    private static void TestCrashCancelsQueuedRequests()
    {
        FakeConnection crashed = new FakeConnection();
        FakeConnection restarted = new FakeConnection();
        FakeFactory factory = new FakeFactory(crashed, restarted);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> active = client.InvokeAsync(Request("diagnostics"), 3000);
            crashed.WaitForWrites(1);
            Task<string> queued = client.InvokeAsync(Request("profile"), 3000);
            crashed.CompleteEof(0);
            ExpectFailure<InvalidOperationException>(active, "A crashed worker must fail the active request.");
            ExpectFailure<InvalidOperationException>(queued, "A crashed worker must cancel queued profile requests rather than replay them.");
            Assert(crashed.WriteCount == 1, "A queued profile must not reach a crashed worker.");

            Task<string> next = client.InvokeAsync(Request("ping"), 3000);
            restarted.WaitForWrites(1);
            restarted.Complete(0, true, "pong", null);
            Assert(next.GetAwaiter().GetResult() == "pong", "A later explicit request must recover after a crash.");
        }
    }

    private static void TestWorkerFailurePreservesPayload()
    {
        FakeConnection connection = new FakeConnection();
        FakeFactory factory = new FakeFactory(connection);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> failed = client.InvokeAsync(Request("profile"), 3000);
            connection.WaitForWrites(1);
            connection.Complete(0, false, "partial-result", "one monitor failed");
            bool sawFailure = false;
            try { failed.GetAwaiter().GetResult(); }
            catch (WorkerRequestException error)
            {
                sawFailure = true;
                Assert(error.Payload == "partial-result", "Worker failures must preserve structured partial results.");
                Assert(error.Message == "one monitor failed", "Worker failures must preserve their error message.");
            }
            Assert(sawFailure, "A worker-reported failure must fault the request.");
            Task<string> next = client.InvokeAsync(Request("ping"), 3000);
            connection.WaitForWrites(2);
            connection.Complete(1, true, "pong", null);
            Assert(next.GetAwaiter().GetResult() == "pong", "A reported operation failure must not discard a healthy worker.");
            Assert(factory.StartCount == 1, "Application-level failures should reuse the worker.");
        }
    }

    private static void TestWorkerStartUsesRequestTimeout()
    {
        FakeConnection late = new FakeConnection();
        SlowFactory factory = new SlowFactory(late, 300);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            DateTime started = DateTime.UtcNow;
            Task<string> request = client.InvokeAsync(Request("ping"), 75);
            ExpectFailure<TimeoutException>(request, "Worker startup must be covered by the request timeout.");
            Assert((DateTime.UtcNow - started).TotalMilliseconds < 250, "A blocked worker start delayed the timeout.");
            Thread.Sleep(350);
            Assert(late.Killed, "A worker that starts after its request timed out must be reaped.");
            Assert(late.WriteCount == 0, "A late worker must not receive the timed-out request.");
        }
    }

    private static void TestOversizedRequestRejectedBeforeStart()
    {
        FakeFactory factory = new FakeFactory();
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Dictionary<string, object> request = Request("ping");
            request["value"] = new string('x', 1024 * 1024 + 1);
            ExpectFailure<InvalidOperationException>(client.InvokeAsync(request, 3000), "Oversized requests must be rejected.");
            Assert(factory.StartCount == 0, "An oversized request must not start the worker.");
        }
    }

    private static void TestDeadIdleWorkerIsReplaced()
    {
        FakeConnection exited = new FakeConnection();
        FakeConnection replacement = new FakeConnection();
        FakeFactory factory = new FakeFactory(exited, replacement);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            Task<string> first = client.InvokeAsync(Request("ping"), 3000);
            exited.WaitForWrites(1);
            exited.Complete(0, true, "pong", null);
            Assert(first.GetAwaiter().GetResult() == "pong", "The first request must use the first worker.");

            exited.Exited = true;
            string observed = null;
            client.IdleExitObserved = delegate(string detail) { observed = detail; };
            Task<string> next = client.InvokeAsync(Request("profile"), 3000);
            replacement.WaitForWrites(1);
            Assert(replacement.ActionAt(0) == "profile", "The replacement worker must receive the new request.");
            replacement.Complete(0, true, "switched", null);
            Assert(next.GetAwaiter().GetResult() == "switched", "A worker that exited while idle must be replaced transparently.");
            Assert(factory.StartCount == 2, "Exactly one replacement worker should start after an idle exit.");
            Assert(exited.WriteCount == 1, "A worker that exited while idle must not receive the next request.");
            Assert(exited.Disposed, "A worker that exited while idle must be released.");
            Assert(observed == "fake worker detail", "The exited worker's error text must be reported, not discarded.");
        }
    }

    private static void TestSplitCrlfAcrossReadBoundary()
    {
        string firstLine = new string('a', 4095);
        string secondLine = "{\"id\":\"2\",\"success\":true,\"payload\":\"ok\"}";
        using (ProcessWorkerConnection connection = new ProcessWorkerConnection(
            new StringReader(firstLine + "\r\n" + secondLine + "\r\n"), null))
        {
            string readOne = connection.ReadLineAsync(4 * 1024 * 1024).GetAwaiter().GetResult();
            string readTwo = connection.ReadLineAsync(4 * 1024 * 1024).GetAwaiter().GetResult();
            string readThree = connection.ReadLineAsync(4 * 1024 * 1024).GetAwaiter().GetResult();
            Assert(readOne == firstLine, "ReadLineAsync must trim CR when CRLF spans the 4096-char read boundary.");
            Assert(readTwo == secondLine, "ReadLineAsync must preserve subsequent line after split CRLF.");
            Assert(readThree == null, "ReadLineAsync must return null at clean EOF.");
        }
    }

    private static void TestTruncatedMidLineEofPreservesErrorText()
    {
        using (ProcessWorkerConnection direct = new ProcessWorkerConnection(
            new StringReader("{\"id\":\"abc\",\"partial\":true"), "stderr detail line"))
        {
            string line = direct.ReadLineAsync(4 * 1024 * 1024).GetAwaiter().GetResult();
            Assert(line == null, "Truncated mid-line EOF without trailing newline must return null.");
        }

        ProcessWorkerConnection connection = new ProcessWorkerConnection(
            new StringReader("{\"id\":\"abc\",\"partial\":true"), "stderr detail line");
        SingleConnectionFactory factory = new SingleConnectionFactory(connection);
        using (WorkerClient client = new WorkerClient("C:\\monitor-tools-test", factory))
        {
            InvalidOperationException error = ExpectFailure<InvalidOperationException>(
                client.InvokeAsync(Request("ping"), 3000),
                "Truncated mid-line EOF must fail with InvalidOperationException instead of returning partial JSON.");
            Assert(error.Message.Contains("closed unexpectedly") && error.Message.Contains("stderr detail line"),
                "Truncated mid-line EOF must route through unexpected-close handling and preserve ErrorText. Actual: " + error.Message);
        }
    }

    private static Dictionary<string, object> Request(string action)
    {
        return new Dictionary<string, object> { { "action", action } };
    }

    private static Dictionary<string, object> ListRequest(bool includeCapabilities, bool includeCurrentInput)
    {
        return new Dictionary<string, object> {
            { "action", "list" },
            { "includeCapabilities", includeCapabilities },
            { "includeCurrentInput", includeCurrentInput }
        };
    }

    private static T ExpectFailure<T>(Task<string> task, string message) where T : Exception
    {
        try { task.GetAwaiter().GetResult(); }
        catch (T expected) { return expected; }
        catch (Exception error) { throw new InvalidOperationException(message + " Received " + error.GetType().Name + ".", error); }
        throw new InvalidOperationException(message + " The task succeeded unexpectedly.");
    }

    private static void Assert(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }

    private sealed class SingleConnectionFactory : IWorkerConnectionFactory
    {
        private readonly IWorkerConnection connection;
        internal SingleConnectionFactory(IWorkerConnection value) { connection = value; }
        public IWorkerConnection Start(string root) { return connection; }
    }

    private sealed class FakeFactory : IWorkerConnectionFactory
    {
        private readonly Queue<FakeConnection> connections = new Queue<FakeConnection>();
        internal int StartCount;

        internal FakeFactory(params FakeConnection[] values)
        {
            foreach (FakeConnection value in values) connections.Enqueue(value);
        }

        public IWorkerConnection Start(string root)
        {
            StartCount++;
            if (connections.Count == 0) throw new InvalidOperationException("No fake worker remains.");
            return connections.Dequeue();
        }
    }

    private sealed class SlowFactory : IWorkerConnectionFactory
    {
        private readonly FakeConnection connection;
        private readonly int delay;
        internal SlowFactory(FakeConnection value, int delayMilliseconds) { connection = value; delay = delayMilliseconds; }
        public IWorkerConnection Start(string root) { Thread.Sleep(delay); return connection; }
    }

    private sealed class FakeConnection : IWorkerConnection
    {
        private sealed class Exchange
        {
            internal string Id;
            internal string Action;
            internal TaskCompletionSource<string> Response = new TaskCompletionSource<string>();
        }

        private readonly object gate = new object();
        private readonly List<Exchange> exchanges = new List<Exchange>();
        private readonly AutoResetEvent wrote = new AutoResetEvent(false);
        private int reads;
        internal bool Killed;
        internal volatile bool Exited;
        internal volatile bool Disposed;

        internal int WriteCount { get { lock (gate) { return exchanges.Count; } } }
        public string ErrorText { get { return "fake worker detail"; } }
        public bool HasExited { get { return Exited; } }

        public Task WriteLineAsync(string line)
        {
            if (Exited) throw new System.IO.IOException("The fake worker pipe is closed.");
            Dictionary<string, object> request = Json.Deserialize<Dictionary<string, object>>(line);
            lock (gate)
            {
                exchanges.Add(new Exchange { Id = Convert.ToString(request["id"]), Action = Convert.ToString(request["action"]) });
            }
            wrote.Set();
            return Task.FromResult(0);
        }

        public Task<string> ReadLineAsync(int maximumBytes)
        {
            lock (gate)
            {
                if (reads >= exchanges.Count) throw new InvalidOperationException("Read was requested before write.");
                return exchanges[reads++].Response.Task;
            }
        }

        internal void WaitForWrites(int count)
        {
            DateTime deadline = DateTime.UtcNow.AddSeconds(3);
            while (WriteCount < count)
            {
                int remaining = (int)Math.Max(1, (deadline - DateTime.UtcNow).TotalMilliseconds);
                if (DateTime.UtcNow >= deadline || !wrote.WaitOne(remaining)) throw new TimeoutException("Timed out waiting for fake worker request " + count + ".");
            }
        }

        internal string ActionAt(int index) { lock (gate) { return exchanges[index].Action; } }

        internal void Complete(int index, bool success, string payload, string error)
        {
            Exchange item; lock (gate) { item = exchanges[index]; }
            item.Response.TrySetResult(Json.Serialize(new Dictionary<string, object> {
                { "id", item.Id }, { "success", success }, { "payload", payload }, { "error", error }
            }));
        }

        internal void CompleteEof(int index)
        {
            Exchange item; lock (gate) { item = exchanges[index]; }
            item.Response.TrySetResult(null);
        }

        public void Kill() { Killed = true; }
        public void Dispose() { Disposed = true; }
    }
}

internal static class WorkerStub
{
    private static int Main(string[] args)
    {
        Console.InputEncoding = new System.Text.UTF8Encoding(false);
        Console.OutputEncoding = new System.Text.UTF8Encoding(false);
        JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = 8 * 1024 * 1024 };
        string line;
        while ((line = Console.ReadLine()) != null)
        {
            // Like the real worker, ignore the BOM a UTF-8 parent console writes ahead of the first request.
            line = line.TrimStart((char)0xFEFF);
            Dictionary<string, object> request = json.Deserialize<Dictionary<string, object>>(line);
            string id = Convert.ToString(request["id"]);
            string action = Convert.ToString(request["action"]);
            if (action == "eof")
            {
                Console.Error.WriteLine("stub stderr crash detail");
                Console.Error.Flush();
                Console.Out.Write("{\"id\":\"" + id + "\",\"partial\":true");
                Console.Out.Flush();
                return 2;
            }
            string payload;
            if (action == "oversized") payload = new string('x', 4 * 1024 * 1024 + 1);
            else if (action == "split-crlf")
            {
                string probe = json.Serialize(new Dictionary<string, object> {
                    { "id", id }, { "success", true },
                    { "payload", "" }, { "error", null }
                });
                int pad = 4095 - probe.Length;
                payload = pad > 0 ? new string('z', pad) : "z";
            }
            else payload = String.Join(" ", args) + "|påss-✓";
            Dictionary<string, object> response = new Dictionary<string, object> {
                { "id", id }, { "success", true },
                { "payload", payload }, { "error", null }
            };
            Console.WriteLine(json.Serialize(response));
        }
        return 0;
    }
}
