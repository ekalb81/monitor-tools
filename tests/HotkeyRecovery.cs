using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

internal static class HotkeyRecoveryTests
{
    private sealed class RegistrationResult
    {
        internal readonly bool Success;
        internal readonly int Error;
        internal RegistrationResult(bool success, int error) { Success = success; Error = error; }
    }

    private sealed class FakeBackend : IHotkeyRegistrationBackend
    {
        internal readonly Dictionary<uint, Queue<RegistrationResult>> Plans = new Dictionary<uint, Queue<RegistrationResult>>();
        internal readonly Dictionary<uint, int> Calls = new Dictionary<uint, int>();
        internal readonly Dictionary<int, uint> Held = new Dictionary<int, uint>();
        internal readonly List<int> Unregistered = new List<int>();

        internal void Plan(uint key, params RegistrationResult[] results)
        {
            Plans[key] = new Queue<RegistrationResult>(results);
        }

        public bool Register(int id, uint modifiers, uint key, out int nativeError)
        {
            Calls[key] = Calls.ContainsKey(key) ? Calls[key] + 1 : 1;
            Queue<RegistrationResult> plan;
            RegistrationResult result = Plans.TryGetValue(key, out plan) && plan.Count > 0
                ? plan.Dequeue() : new RegistrationResult(true, 0);
            nativeError = result.Error;
            if (result.Success) Held[id] = key;
            return result.Success;
        }

        public void Unregister(int id)
        {
            Unregistered.Add(id);
            Held.Remove(id);
        }
    }

    private sealed class ManualScheduler : IHotkeyRetryScheduler
    {
        internal Action Current;
        internal int ScheduleCount;
        internal int CancelCount;
        internal bool Disposed;

        public void Schedule(int delayMilliseconds, Action callback)
        {
            Assert(delayMilliseconds > 0, "Retry delay must be positive.");
            Current = callback;
            ScheduleCount++;
        }

        public void Cancel()
        {
            Current = null;
            CancelCount++;
        }

        internal void Fire()
        {
            Action callback = Current;
            Assert(callback != null, "Expected a pending retry callback.");
            Current = null;
            callback();
        }

        public void Dispose() { Disposed = true; Current = null; }
    }

    private static RegistrationResult Ok() { return new RegistrationResult(true, 0); }
    private static RegistrationResult Conflict() { return new RegistrationResult(false, 1409); }

    private static bool Parse(string value, out uint modifiers, out uint key)
    {
        modifiers = 2;
        key = 0;
        if (String.IsNullOrWhiteSpace(value) || !value.StartsWith("HK", StringComparison.Ordinal)) return false;
        return UInt32.TryParse(value.Substring(2), out key) && key > 0;
    }

    private static Dictionary<string, string> Values(params string[] hotkeys)
    {
        Dictionary<string, string> values = new Dictionary<string, string>();
        for (int i = 0; i < hotkeys.Length; i++) values["profile-" + i] = hotkeys[i];
        return values;
    }

    private static void Assert(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private static int Calls(FakeBackend backend, uint key)
    {
        int count;
        return backend.Calls.TryGetValue(key, out count) ? count : 0;
    }

    private static void TransientConflictRecovers()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(1, Conflict(), Ok());
        List<HotkeyFailure> failures = new List<HotkeyFailure>();
        using (HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 10, 1000))
        {
            manager.RegistrationFailed += delegate(List<HotkeyFailure> items) { failures.AddRange(items); };
            manager.Replace(Values("HK1"));
            Assert(backend.Held.Count == 0 && scheduler.Current != null, "A transient conflict should schedule recovery.");
            scheduler.Fire();
            Assert(backend.Held.Values.Contains((uint)1), "The retried key should become registered.");
            Assert(failures.Count == 0, "A recovered conflict must not be reported.");
            Assert(Calls(backend, 1) == 2 && scheduler.Current == null, "Recovery should stop after success.");
        }
    }

    private static void PersistentConflictReportsNativeError()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(2, Conflict(), Conflict(), Conflict());
        List<HotkeyFailure> failures = new List<HotkeyFailure>();
        using (HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 3, 1))
        {
            manager.RegistrationFailed += delegate(List<HotkeyFailure> items) { failures.AddRange(items); };
            manager.Replace(Values("HK2"));
            Assert(failures.Count == 0, "A conflict must stay quiet while retries remain.");
            scheduler.Fire();
            Assert(failures.Count == 0, "A conflict must stay quiet before the final attempt.");
            scheduler.Fire();
            Assert(failures.Count == 1, "A persistent conflict should be reported once.");
            Assert(failures[0].NativeError == 1409 && failures[0].Attempts == 3,
                "The failure must preserve the native error and attempt count.");
            Assert(scheduler.Current == null, "Persistent failure should stop retrying at the bound.");
        }
    }

    private static void SuccessfulKeysStayRegisteredDuringRecovery()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(3, Ok());
        backend.Plan(4, Conflict(), Conflict(), Ok());
        using (HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 5, 1))
        {
            manager.Replace(Values("HK3", "HK4"));
            Assert(backend.Held.Values.Contains((uint)3), "The successful key should be held immediately.");
            scheduler.Fire();
            Assert(backend.Held.Values.Contains((uint)3), "Retrying another key must not release a successful registration.");
            Assert(backend.Unregistered.Count == 0 && Calls(backend, 3) == 1,
                "Successful registrations must not be unregistered or retried.");
            scheduler.Fire();
            Assert(backend.Held.Values.Contains((uint)3) && backend.Held.Values.Contains((uint)4),
                "Both registrations should remain held after recovery.");
        }
    }

    private static void ReplacementCancelsOldRecovery()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(5, Conflict(), Ok());
        using (HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 5, 1))
        {
            manager.Replace(Values("HK5"));
            Action stale = scheduler.Current;
            Assert(stale != null, "The old configuration should have a retry pending.");
            manager.Replace(Values("HK6"));
            Assert(backend.Held.Values.SequenceEqual(new[] { (uint)6 }), "Replacement should register only the new configuration.");
            int oldCalls = Calls(backend, 5);
            stale();
            Assert(Calls(backend, 5) == oldCalls, "A canceled callback must not retry the old configuration.");
            Assert(backend.Held.Values.SequenceEqual(new[] { (uint)6 }), "A stale callback must not disturb the replacement.");
        }
    }

    private static void DisposalCancelsAndReleases()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(7, Ok());
        backend.Plan(8, Conflict(), Ok());
        HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 5, 1);
        manager.Replace(Values("HK7", "HK8"));
        Action stale = scheduler.Current;
        manager.Dispose();
        Assert(scheduler.Disposed && backend.Held.Count == 0, "Disposal must cancel scheduling and release registered keys.");
        int pendingCalls = Calls(backend, 8);
        stale();
        Assert(Calls(backend, 8) == pendingCalls, "A callback after disposal must be inert.");
        bool threw = false;
        try { manager.Replace(Values("HK9")); } catch (ObjectDisposedException) { threw = true; }
        Assert(threw, "A disposed manager must reject replacement.");
    }

    private static void InvalidAndNonTransientFailuresDoNotRetry()
    {
        FakeBackend backend = new FakeBackend();
        ManualScheduler scheduler = new ManualScheduler();
        backend.Plan(10, new RegistrationResult(false, 87));
        List<HotkeyFailure> failures = new List<HotkeyFailure>();
        using (HotkeyRegistrationManager manager = new HotkeyRegistrationManager(backend, scheduler, Parse, 5, 1))
        {
            manager.RegistrationFailed += delegate(List<HotkeyFailure> items) { failures.AddRange(items); };
            manager.Replace(Values("invalid", "HK10"));
            Assert(failures.Count == 2 && failures.Any(delegate(HotkeyFailure item) { return item.Invalid; }),
                "Invalid and non-transient failures should be reported immediately.");
            Assert(failures.Any(delegate(HotkeyFailure item) { return item.NativeError == 87 && item.Attempts == 1; }),
                "A non-transient native failure should retain its error.");
            Assert(scheduler.Current == null, "Non-transient failures must not schedule retries.");
        }
    }

    private const string LogVariable = "MONITOR_TOOLS_LOG_DIRECTORY";

    private static void WithLogDirectory(string value, Action action)
    {
        string previous = Environment.GetEnvironmentVariable(LogVariable);
        Environment.SetEnvironmentVariable(LogVariable, value);
        try { action(); }
        finally { Environment.SetEnvironmentVariable(LogVariable, previous); }
    }

    private static string NewLogRoot()
    {
        return Path.Combine(Path.GetTempPath(), "monitor-tools-traylog-" + Guid.NewGuid().ToString("N"));
    }

    private static void RemoveLogRoot(string root)
    {
        if (Directory.Exists(root) && Path.GetFileName(root).StartsWith("monitor-tools-traylog-", StringComparison.Ordinal)) Directory.Delete(root, true);
    }

    private static void TrayLogResolvesItsDirectory()
    {
        string configured = Path.Combine(Path.GetTempPath(), "monitor-tools-traylog-resolution");
        WithLogDirectory(configured, delegate {
            Assert(TrayLog.LogDirectory() == configured, "MONITOR_TOOLS_LOG_DIRECTORY must select the log directory.");
            Assert(TrayLog.LogPath() == Path.Combine(configured, "tray-error.log"), "The log file must be tray-error.log in that directory.");
        });
        string fallback = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Monitor Tools", "logs");
        foreach (string unset in new string[] { null, "", "   " })
            WithLogDirectory(unset, delegate {
                Assert(TrayLog.LogDirectory() == fallback, "Without the variable the log belongs in %LOCALAPPDATA%\\Monitor Tools\\logs.");
            });
    }

    private static void TrayLogAppendsTimestampedEntries()
    {
        string root = NewLogRoot();
        try
        {
            WithLogDirectory(Path.Combine(root, "nested"), delegate {
                Exception thrown = null;
                try { throw new InvalidOperationException("first failure"); } catch (Exception error) { thrown = error; }
                Assert(TrayLog.Write("UI thread exception", thrown), "A normal write must report success.");
                Assert(TrayLog.Write("Startup failure", new ArgumentException("second failure")), "A second write must succeed.");
                string text = File.ReadAllText(TrayLog.LogPath());
                Assert(text.Contains("UI thread exception") && text.Contains("System.InvalidOperationException: first failure"),
                    "An entry must carry its source, exception type, and message.");
                Assert(text.Contains("   at "), "An entry must carry the stack trace.");
                Assert(text.IndexOf("first failure", StringComparison.Ordinal) < text.IndexOf("second failure", StringComparison.Ordinal),
                    "Entries must be appended in order.");
                Assert(System.Text.RegularExpressions.Regex.Matches(text, @"(?m)^\[\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}[+-]\d\d:\d\d\] ").Count == 2,
                    "Each entry must start with its own timestamp.");
            });
        }
        finally { RemoveLogRoot(root); }
    }

    private static void TrayLogStaysUnderItsCap()
    {
        string root = NewLogRoot();
        try
        {
            WithLogDirectory(root, delegate {
                string filler = new string('x', 4000);
                for (int i = 0; i < 200; i++)
                {
                    Assert(TrayLog.Write("entry-" + i, new InvalidOperationException(filler)), "Writes must keep succeeding at the cap.");
                    long length = new FileInfo(TrayLog.LogPath()).Length;
                    Assert(length <= TrayLog.MaxBytes, "The log must never exceed " + TrayLog.MaxBytes + " bytes (was " + length + ").");
                }
                string text = File.ReadAllText(TrayLog.LogPath());
                Assert(text.Contains("entry-199"), "The newest entry must survive trimming.");
                Assert(!text.Contains("entry-0\r\n"), "The oldest entries must be dropped.");
                Assert(text.Contains("older entries removed"), "Trimming must leave a marker.");
                Assert(TrayLog.Write("one huge entry", new InvalidOperationException(new string('y', 1000000))), "An oversized entry must be written truncated.");
                Assert(new FileInfo(TrayLog.LogPath()).Length <= TrayLog.MaxBytes, "An oversized entry must still respect the cap.");
            });
        }
        finally { RemoveLogRoot(root); }
    }

    private static void TrayLogNeverThrows()
    {
        string root = NewLogRoot();
        try
        {
            Directory.CreateDirectory(root);
            string blocker = Path.Combine(root, "not-a-directory");
            File.WriteAllText(blocker, "a file where the log directory should be");
            WithLogDirectory(blocker, delegate {
                Assert(!TrayLog.Write("unwritable", new InvalidOperationException("ignored")), "An unwritable log directory must be reported as false, not thrown.");
            });
            WithLogDirectory(root + "\\bad<>|name", delegate {
                Assert(!TrayLog.Write("illegal", new InvalidOperationException("ignored")), "An illegal path must be reported as false, not thrown.");
            });
            WithLogDirectory(Path.Combine(root, "ok"), delegate {
                Assert(TrayLog.Write("null fault", null), "A missing exception object must still be logged.");
            });
        }
        finally { RemoveLogRoot(root); }
    }

    private static void FaultNoticesAreRateLimitedNotSuppressed()
    {
        FaultThrottle throttle = new FaultThrottle(TimeSpan.FromSeconds(60));
        DateTime start = new DateTime(2026, 1, 1, 12, 0, 0, DateTimeKind.Utc);
        Assert(throttle.TryAcquire(start), "The first fault must be shown.");
        Assert(!throttle.TryAcquire(start.AddSeconds(1)), "A fault right after a notice must be held back.");
        Assert(!throttle.TryAcquire(start.AddSeconds(59)), "A fault inside the interval must be held back.");
        Assert(throttle.TryAcquire(start.AddSeconds(60)), "A later, different fault must be shown once the interval has passed.");
        Assert(!throttle.TryAcquire(start.AddSeconds(61)), "The interval restarts at the last notice.");
        Assert(throttle.TryAcquire(start.AddSeconds(30)), "A clock moved backwards must not mute notices.");
    }

    private static void StartupCleanupRunsEveryStepAndNeverThrows()
    {
        List<string> ran = new List<string>();
        TrayProgram.RunAll(
            delegate { ran.Add("one"); throw new InvalidOperationException("cleanup failure one"); },
            delegate { ran.Add("two"); },
            delegate { ran.Add("three"); throw new ObjectDisposedException("three"); },
            delegate { ran.Add("four"); });
        Assert(String.Join(",", ran.ToArray()) == "one,two,three,four", "A failing cleanup step must not skip later steps or escape.");
    }

    private sealed class MockTrayWorkerConnection : IWorkerConnection
    {
        private readonly Func<Dictionary<string, object>, string> handler;
        private readonly Queue<string> responses = new Queue<string>();
        private readonly object gate = new object();
        private TaskCompletionSource<string> waiter;

        internal MockTrayWorkerConnection(Func<Dictionary<string, object>, string> requestHandler)
        {
            handler = requestHandler;
        }

        public string ErrorText { get { return ""; } }
        public bool HasExited { get { return false; } }
        public void Kill() { }
        public void Dispose()
        {
            lock (gate)
            {
                if (waiter != null) { waiter.TrySetResult(null); waiter = null; }
            }
        }

        public Task WriteLineAsync(string line)
        {
            JavaScriptSerializer json = new JavaScriptSerializer();
            Dictionary<string, object> request = json.Deserialize<Dictionary<string, object>>(line);
            Task.Run(delegate {
                string responseLine = handler(request);
                lock (gate)
                {
                    if (waiter != null)
                    {
                        TaskCompletionSource<string> pending = waiter;
                        waiter = null;
                        pending.TrySetResult(responseLine);
                    }
                    else
                    {
                        responses.Enqueue(responseLine);
                    }
                }
            });
            return Task.FromResult(0);
        }

        public Task<string> ReadLineAsync(int maximumBytes)
        {
            lock (gate)
            {
                if (responses.Count > 0) return Task.FromResult(responses.Dequeue());
                waiter = new TaskCompletionSource<string>();
                return waiter.Task;
            }
        }
    }

    private sealed class MockTrayWorkerFactory : IWorkerConnectionFactory
    {
        private readonly Func<Dictionary<string, object>, string> handler;
        internal MockTrayWorkerFactory(Func<Dictionary<string, object>, string> requestHandler) { handler = requestHandler; }
        public IWorkerConnection Start(string root) { return new MockTrayWorkerConnection(handler); }
    }

    private static string WorkerResponse(string id, bool success, string payload, string error)
    {
        return new JavaScriptSerializer().Serialize(new { id = id, success = success, payload = payload, error = error });
    }

    private static string NewTrayAppRoot()
    {
        string root = Path.Combine(Path.GetTempPath(), "monitor-tools-trayapp-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        return root;
    }

    private static void RemoveTrayAppRoot(string root)
    {
        if (Directory.Exists(root) && Path.GetFileName(root).StartsWith("monitor-tools-trayapp-", StringComparison.Ordinal))
            Directory.Delete(root, true);
    }

    private static void RunOnSta(Action action)
    {
        Exception failure = null;
        Thread thread = new Thread(delegate() {
            System.Windows.Forms.Timer kick = new System.Windows.Forms.Timer { Interval = 1 };
            kick.Tick += delegate {
                kick.Stop();
                kick.Dispose();
                try { action(); }
                catch (Exception error) { failure = error; }
                finally { Application.ExitThread(); }
            };
            kick.Start();
            Application.Run();
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        if (!thread.Join(15000)) throw new TimeoutException("STA tray test timed out.");
        if (failure != null) throw new InvalidOperationException("STA tray test failed: " + failure.Message, failure);
    }

    private static void PumpUntil(Func<bool> condition, int timeoutMs, string description)
    {
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!condition())
        {
            if (DateTime.UtcNow > deadline) throw new TimeoutException("Timed out waiting for: " + description);
            Application.DoEvents();
            Thread.Sleep(5);
        }
        Application.DoEvents();
    }

    private static void PumpUntil(Func<bool> condition, int timeoutMs)
    {
        PumpUntil(condition, timeoutMs, "tray UI condition");
    }

    private static T GetField<T>(object target, string name)
    {
        FieldInfo field = target.GetType().GetField(name, BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public);
        Assert(field != null, "Missing field: " + name);
        return (T)field.GetValue(target);
    }

    private static void SetField(object target, string name, object value)
    {
        FieldInfo field = target.GetType().GetField(name, BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public);
        Assert(field != null, "Missing field: " + name);
        field.SetValue(target, value);
    }

    private static object CallMethod(object target, string name, params object[] args)
    {
        MethodInfo method = target.GetType().GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public);
        Assert(method != null, "Missing method: " + name);
        return method.Invoke(target, args);
    }

    private static void RelativeAndEmptyConfigPathRejected()
    {
        RunOnSta(delegate {
            foreach (string pointerText in new[] { "data\\monitor-profiles.json", "   " })
            {
                string root = NewTrayAppRoot();
                try
                {
                    File.WriteAllText(Path.Combine(root, "config-path.txt"), pointerText);
                    bool threw = false;
                    try
                    {
                        using (TrayApplication tray = new TrayApplication(root, new MockTrayWorkerFactory(r => WorkerResponse(Convert.ToString(r["id"]), true, "[]", null)))) { }
                    }
                    catch (InvalidDataException error)
                    {
                        threw = error.Message.Contains("The installed configuration path must be absolute. Run Repair.");
                    }
                    Assert(threw, "Invalid config-path.txt '" + pointerText + "' must throw InvalidDataException.");
                }
                finally { RemoveTrayAppRoot(root); }
            }
        });
    }

    private static void HotkeyMapRespectsTopLevelPresenceAndHashTracksFile()
    {
        RunOnSta(delegate {
            string root = NewTrayAppRoot();
            try
            {
                string configPath = Path.Combine(root, "monitor-profiles.json");
                MockTrayWorkerFactory factory = new MockTrayWorkerFactory(r => WorkerResponse(Convert.ToString(r["id"]), true, "[]", null));
                using (TrayApplication tray = new TrayApplication(root, factory))
                {
                    PumpUntil(() => !GetField<bool>(tray, "scanRunning"), 3000);
                    Assert(GetField<string>(tray, "configHash") == "absent", "Missing config file must set configHash to 'absent'.");

                    byte[] bom = new UTF8Encoding(true).GetPreamble();
                    byte[] body = new UTF8Encoding(false).GetBytes("{\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":{},\"settings\":{\"hotkeys\":{\"focus\":\"Ctrl+Alt+2\"}}}");
                    byte[] raw = bom.Concat(body).ToArray();
                    File.WriteAllBytes(configPath, raw);
                    string expectedSha;
                    using (SHA256 sha = SHA256.Create()) expectedSha = BitConverter.ToString(sha.ComputeHash(raw)).Replace("-", "").ToLowerInvariant();

                    CallMethod(tray, "LoadConfig");
                    Assert(GetField<string>(tray, "configHash") == expectedSha, "LoadConfig must compute SHA-256 of exact file bytes.");
                    Dictionary<string, string> map = (Dictionary<string, string>)CallMethod(tray, "HotkeyMap");
                    Assert(map.Count == 0, "Empty top-level hotkeys object must not fall back to settings.hotkeys.");

                    File.WriteAllText(configPath, "{\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":null,\"settings\":{\"hotkeys\":{\"focus\":\"Ctrl+Alt+2\"}}}", new UTF8Encoding(false));
                    CallMethod(tray, "LoadConfig");
                    map = (Dictionary<string, string>)CallMethod(tray, "HotkeyMap");
                    Assert(map.Count == 0, "Explicit null top-level hotkeys must not fall back to settings.hotkeys.");

                    Dictionary<string, object> fallbackConfig = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(
                        "{\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"settings\":{\"hotkeys\":{\"focus\":\"Ctrl+Alt+2\"}}}");
                    SetField(tray, "config", TrayApplication.NormalizeDictionary(fallbackConfig));
                    map = (Dictionary<string, string>)CallMethod(tray, "HotkeyMap");
                    Assert(map.Count == 1 && map["focus"] == "Ctrl+Alt+2", "Absent top-level hotkeys must fall back to settings.hotkeys.");
                    tray.ExitThread();
                }
            }
            finally { RemoveTrayAppRoot(root); }
        });
    }

    private static void SaveConcurrencyHashAndPendingSaveIsolation()
    {
        RunOnSta(delegate {
            string root = NewTrayAppRoot();
            try
            {
                string configPath = Path.Combine(root, "monitor-profiles.json");
                string initialJson = "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":{}}";
                File.WriteAllText(configPath, initialJson, new UTF8Encoding(false));
                string expectedSha;
                using (SHA256 sha = SHA256.Create())
                    expectedSha = BitConverter.ToString(sha.ComputeHash(File.ReadAllBytes(configPath))).Replace("-", "").ToLowerInvariant();

                ManualResetEventSlim saveGate = new ManualResetEventSlim(false);
                bool failSave = true;
                List<string> sentHashes = new List<string>();
                List<string> executedProfiles = new List<string>();
                MockTrayWorkerFactory factory = new MockTrayWorkerFactory(delegate(Dictionary<string, object> req) {
                    string id = Convert.ToString(req["id"]);
                    string action = Convert.ToString(req["action"]);
                    if (action == "list") return WorkerResponse(id, true, "[]", null);
                    if (action == "saveConfig")
                    {
                        sentHashes.Add(req.ContainsKey("expectedConfigHash") ? Convert.ToString(req["expectedConfigHash"]) : null);
                        saveGate.Wait();
                        if (failSave) return WorkerResponse(id, false, "", "Profiles changed while the editor was open.");
                        return WorkerResponse(id, true, "{\"Status\":\"saved\"}", null);
                    }
                    if (action == "profile")
                    {
                        executedProfiles.Add(Convert.ToString(req["profile"]));
                        return WorkerResponse(id, true, "{\"Success\":true,\"Results\":[{\"ApiAccepted\":true,\"Status\":\"Accepted\"}]}", null);
                    }
                    return WorkerResponse(id, false, "", "Unexpected action");
                });

                using (TrayApplication tray = new TrayApplication(root, factory))
                {
                    List<string> alerts = new List<string>();
                    tray.AlertHandler = delegate(string text, string caption, MessageBoxIcon iconType) { alerts.Add(text); };
                    PumpUntil(() => !GetField<bool>(tray, "scanRunning"), 3000, "initial scanRunning=false");

                    // While commandRunning is true, ShowEditor must return early without opening an editor.
                    SetField(tray, "commandRunning", true);
                    CallMethod(tray, "ShowEditor");
                    Assert(GetField<ProfileEditor>(tray, "openEditor") == null, "ShowEditor must not open while commandRunning is true.");
                    SetField(tray, "commandRunning", false);

                    // Queue a profile behind a failing saveConfig; pendingProfile must stay untouched.
                    SetField(tray, "pendingProfile", "keep-pending");
                    Dictionary<string, object> updated = TrayApplication.NormalizeDictionary(new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(initialJson));
                    Task saveTask = tray.SaveEditorResultAsync(updated, expectedSha);
                    PumpUntil(() => GetField<bool>(tray, "settingsRunning"), 2000, "first settingsRunning=true");
                    CallMethod(tray, "RunProfile", "other-pc", null);
                    Assert(GetField<string>(tray, "pendingSaveProfile") == "other-pc", "RunProfile while settingsRunning must use pendingSaveProfile.");
                    Assert(GetField<string>(tray, "pendingProfile") == "keep-pending", "pendingSaveProfile must not overwrite pendingProfile.");
                    saveGate.Set();
                    PumpUntil(() => saveTask.IsCompleted, 3000, "first saveTask.IsCompleted");
                    Assert(sentHashes.Count == 1 && sentHashes[0] == expectedSha, "saveConfig must send expectedConfigHash.");
                    Assert(alerts.Count == 1 && alerts[0].Contains("Profiles changed"), "Failed save must surface alert.");
                    Assert(GetField<string>(tray, "pendingSaveProfile") == null, "Failed save must clear pendingSaveProfile.");
                    Assert(GetField<string>(tray, "pendingProfile") == "keep-pending", "Failed save must not discard pendingProfile.");
                    Assert(executedProfiles.Count == 0, "Failed save must not run queued pendingSaveProfile.");

                    // Now succeed saveConfig with queued pendingSaveProfile and verify it runs and formats completion.
                    SetField(tray, "pendingProfile", null);
                    failSave = false;
                    saveGate.Reset();
                    Task saveSuccessTask = tray.SaveEditorResultAsync(updated, expectedSha);
                    PumpUntil(() => GetField<bool>(tray, "settingsRunning"), 2000, "second settingsRunning=true");
                    CallMethod(tray, "RunProfile", "other-pc", null);
                    saveGate.Set();
                    PumpUntil(() => saveSuccessTask.IsCompleted && executedProfiles.Count == 1 && !GetField<bool>(tray, "commandRunning"), 4000, "second save + queued profile completion");

                    // A failing RunProfile must clear pendingProfile without discarding pendingSaveProfile.
                    SetField(tray, "pendingSaveProfile", "keep-save-pending");
                    SetField(tray, "pendingProfile", "drop-on-fail");
                    MockTrayWorkerFactory failingProfileFactory = new MockTrayWorkerFactory(r =>
                        Convert.ToString(r["action"]) == "list"
                            ? WorkerResponse(Convert.ToString(r["id"]), true, "[]", null)
                            : WorkerResponse(Convert.ToString(r["id"]), false, "", "Switch failed"));
                    using (TrayApplication failingTray = new TrayApplication(root, failingProfileFactory))
                    {
                        failingTray.AlertHandler = delegate { };
                        PumpUntil(() => !GetField<bool>(failingTray, "scanRunning"), 3000, "failingTray scan");
                        SetField(failingTray, "pendingSaveProfile", "keep-save-pending");
                        SetField(failingTray, "pendingProfile", "drop-on-fail");
                        CallMethod(failingTray, "RunProfile", "other-pc", null);
                        PumpUntil(() => !GetField<bool>(failingTray, "commandRunning"), 3000, "failing RunProfile completion");
                        Assert(GetField<string>(failingTray, "pendingProfile") == null, "Failed RunProfile must clear pendingProfile.");
                        Assert(GetField<string>(failingTray, "pendingSaveProfile") == "keep-save-pending", "Failed RunProfile must not clear pendingSaveProfile.");
                        failingTray.ExitThread();
                    }
                    Assert(GetField<string>(tray, "recent") == "Completed other-pc: 1/1 accepted.",
                        "Queued profile after save must summarize completion cleanly, got: " + GetField<string>(tray, "recent"));
                    tray.ExitThread();
                }
            }
            finally { RemoveTrayAppRoot(root); }
        });
    }

    private static void RecentPreservesSyncLoadAndHotkeyFailuresAfterSave()
    {
        RunOnSta(delegate {
            string root = NewTrayAppRoot();
            try
            {
                string configPath = Path.Combine(root, "monitor-profiles.json");
                File.WriteAllText(configPath, "{\"schemaVersion\":2,\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":{}}", new UTF8Encoding(false));
                string writeOnSave = "{\"schemaVersion\":2,\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":{\"focus\":\"Ctrl+A+B\"}}";

                MockTrayWorkerFactory factory = new MockTrayWorkerFactory(delegate(Dictionary<string, object> req) {
                    string id = Convert.ToString(req["id"]);
                    string action = Convert.ToString(req["action"]);
                    if (action == "list") return WorkerResponse(id, true, "[]", null);
                    if (action == "saveConfig")
                    {
                        File.WriteAllText(configPath, writeOnSave, new UTF8Encoding(false));
                        return WorkerResponse(id, true, "{\"Status\":\"saved\"}", null);
                    }
                    return WorkerResponse(id, false, "", "Unexpected action");
                });

                using (TrayApplication tray = new TrayApplication(root, factory))
                {
                    tray.AlertHandler = delegate { };
                    PumpUntil(() => !GetField<bool>(tray, "scanRunning"), 3000);

                    Dictionary<string, object> payload = TrayApplication.NormalizeDictionary(new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(
                        "{\"schemaVersion\":2,\"profiles\":{\"focus\":{\"id-a\":\"hdmi1\"}},\"hotkeys\":{}}"));
                    Task invalidHotkeySave = tray.SaveEditorResultAsync(payload, GetField<string>(tray, "configHash"));
                    PumpUntil(() => invalidHotkeySave.IsCompleted, 3000);
                    string afterHotkeyError = GetField<string>(tray, "recent");
                    Assert(afterHotkeyError.StartsWith("Hotkey unavailable:", StringComparison.Ordinal),
                        "Synchronous HotkeyRegistrationFailed must not be overwritten by save confirmation; got: " + afterHotkeyError);

                    writeOnSave = "{invalid-json";
                    Task invalidJsonSave = tray.SaveEditorResultAsync(payload, GetField<string>(tray, "configHash"));
                    PumpUntil(() => invalidJsonSave.IsCompleted, 3000);
                    string afterLoadError = GetField<string>(tray, "recent");
                    Assert(afterLoadError.StartsWith("Configuration error:", StringComparison.Ordinal),
                        "Synchronous LoadConfig failure must not be overwritten by save confirmation; got: " + afterLoadError);
                    tray.ExitThread();
                }
            }
            finally { RemoveTrayAppRoot(root); }
        });
    }

    private static void DeferredMenuSwapsOnCloseAndDisposesOnExit()
    {
        RunOnSta(delegate {
            string root = NewTrayAppRoot();
            try
            {
                MockTrayWorkerFactory factory = new MockTrayWorkerFactory(r => WorkerResponse(Convert.ToString(r["id"]), true, "[]", null));
                using (TrayApplication tray = new TrayApplication(root, factory))
                {
                    PumpUntil(() => !GetField<bool>(tray, "scanRunning"), 3000);
                    NotifyIcon icon = GetField<NotifyIcon>(tray, "icon");
                    ContextMenuStrip menu1 = icon.ContextMenuStrip;
                    Assert(menu1 != null, "Initial context menu must exist.");
                    int closedSignals = 0;
                    menu1.Closed += delegate { closedSignals++; };
                    menu1.Show(new Point(0, 0));
                    Application.DoEvents();
                    Assert(menu1.Visible, "Context menu must report Visible while open.");

                    CallMethod(tray, "BuildMenu");
                    ContextMenuStrip deferred1 = GetField<ContextMenuStrip>(tray, "deferredMenu");
                    Assert(deferred1 != null && object.ReferenceEquals(icon.ContextMenuStrip, menu1),
                        "BuildMenu while open must defer replacement rather than replacing active menu.");

                    CallMethod(tray, "BuildMenu");
                    ContextMenuStrip deferred2 = GetField<ContextMenuStrip>(tray, "deferredMenu");
                    Assert(deferred2 != null && !object.ReferenceEquals(deferred1, deferred2) && deferred1.IsDisposed,
                        "Repeated BuildMenu while open must replace and dispose earlier deferredMenu.");

                    CallMethod(tray, "BuildMenu");
                    ContextMenuStrip deferred3 = GetField<ContextMenuStrip>(tray, "deferredMenu");
                    Assert(deferred3 != null && deferred2.IsDisposed, "Third BuildMenu must dispose second deferredMenu.");

                    FieldInfo closedKeyField = typeof(ToolStripDropDown).GetField("EventClosed", BindingFlags.Static | BindingFlags.NonPublic);
                    if (closedKeyField != null)
                    {
                        System.ComponentModel.EventHandlerList events = (System.ComponentModel.EventHandlerList)typeof(System.ComponentModel.Component)
                            .GetProperty("Events", BindingFlags.Instance | BindingFlags.NonPublic)
                            .GetValue(menu1, null);
                        Delegate closedList = events[closedKeyField.GetValue(null)];
                        int applyCount = closedList == null ? 0 : closedList.GetInvocationList().Count(d => d.Method.Name == "ApplyDeferredMenu");
                        Assert(applyCount == 1, "Repeated BuildMenu while open must attach ApplyDeferredMenu only once; got " + applyCount);
                    }

                    menu1.Close();
                    Application.DoEvents();
                    Assert(closedSignals == 1, "Menu Closed should fire once.");
                    Assert(object.ReferenceEquals(icon.ContextMenuStrip, deferred3), "Closing open menu must swap in latest deferredMenu.");
                    Assert(menu1.IsDisposed, "Previous open menu must be disposed after swap.");
                    Assert(GetField<ContextMenuStrip>(tray, "deferredMenu") == null, "deferredMenu must be cleared after swap.");

                    // Now leave a deferredMenu pending when ExitThreadCore runs and verify both menus are disposed.
                    deferred3.Show(new Point(0, 0));
                    Application.DoEvents();
                    CallMethod(tray, "BuildMenu");
                    ContextMenuStrip pendingOnExit = GetField<ContextMenuStrip>(tray, "deferredMenu");
                    Assert(pendingOnExit != null, "Expected pending deferredMenu before exit.");
                    tray.ExitThread();
                    Assert(deferred3.IsDisposed && pendingOnExit.IsDisposed, "ExitThreadCore must dispose both current and deferred menus.");
                    Assert(GetField<ContextMenuStrip>(tray, "deferredMenu") == null, "ExitThreadCore must clear deferredMenu.");
                }
            }
            finally { RemoveTrayAppRoot(root); }
        });
    }

    private static void ScheduleRescanSwallowsExitExceptions()
    {
        RunOnSta(delegate {
            string root = NewTrayAppRoot();
            try
            {
                MockTrayWorkerFactory factory = new MockTrayWorkerFactory(r => WorkerResponse(Convert.ToString(r["id"]), true, "[]", null));
                TrayApplication tray = new TrayApplication(root, factory);
                PumpUntil(() => !GetField<bool>(tray, "scanRunning"), 3000);
                Control dispatcher = GetField<Control>(tray, "dispatcher");

                // Force InvokeRequired with disposed/destroyed dispatcher handle while exiting == false to exercise BeginInvoke catch.
                dispatcher.Dispose();
                Exception threadError = null;
                Thread bg = new Thread(delegate() {
                    try { CallMethod(tray, "ScheduleRescan"); }
                    catch (Exception ex) { threadError = ex; }
                });
                bg.Start();
                bg.Join();
                Assert(threadError == null, "ScheduleRescan must swallow ObjectDisposedException/InvalidOperationException on background thread.");

                tray.ExitThread();
                tray.Dispose();
                Thread afterExit = new Thread(delegate() {
                    try { CallMethod(tray, "ScheduleRescan"); }
                    catch (Exception ex) { threadError = ex; }
                });
                afterExit.Start();
                afterExit.Join();
                Assert(threadError == null, "ScheduleRescan after ExitThread must not throw.");
            }
            finally { RemoveTrayAppRoot(root); }
        });
    }

    internal static int Main()
    {
        try
        {
            TransientConflictRecovers();
            PersistentConflictReportsNativeError();
            SuccessfulKeysStayRegisteredDuringRecovery();
            ReplacementCancelsOldRecovery();
            DisposalCancelsAndReleases();
            InvalidAndNonTransientFailuresDoNotRetry();
            Console.WriteLine("PASS: hotkey recovery is bounded, preserves successful registrations, and cancels stale work.");
            TrayLogResolvesItsDirectory();
            TrayLogAppendsTimestampedEntries();
            TrayLogStaysUnderItsCap();
            TrayLogNeverThrows();
            Console.WriteLine("PASS: tray error log resolves its directory, appends timestamped entries, stays under its cap, and never throws.");
            FaultNoticesAreRateLimitedNotSuppressed();
            StartupCleanupRunsEveryStepAndNeverThrows();
            Console.WriteLine("PASS: fault notices are rate limited rather than suppressed, and startup cleanup isolates each step.");
            RelativeAndEmptyConfigPathRejected();
            HotkeyMapRespectsTopLevelPresenceAndHashTracksFile();
            SaveConcurrencyHashAndPendingSaveIsolation();
            RecentPreservesSyncLoadAndHotkeyFailuresAfterSave();
            DeferredMenuSwapsOnCloseAndDisposesOnExit();
            ScheduleRescanSwallowsExitExceptions();
            Console.WriteLine("PASS: tray config path, hash concurrency, pendingSave isolation, deferred menu swap, and rescan shutdown guards pass.");
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
            return 1;
        }
    }
}
