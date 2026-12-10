using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Web.Script.Serialization;
using MonitorTools.Engine;

internal static class EngineWorkerTests
{
    private sealed class SetResult
    {
        internal bool Accepted;
        internal int Error;
        internal Exception Exception;
        internal SetResult(bool accepted, int error) { Accepted = accepted; Error = error; }
        internal SetResult(Exception error) { Exception = error; }
    }

    private sealed class WriteCall
    {
        internal IntPtr Handle;
        internal byte Code;
        internal uint Value;
    }

    private sealed class FakeBackend : IMonitorBackend
    {
        internal readonly List<MonitorRecord> Monitors = new List<MonitorRecord>();
        internal readonly Dictionary<string, KeyValuePair<uint, uint>> Ranges = new Dictionary<string, KeyValuePair<uint, uint>>();
        internal readonly Dictionary<string, Queue<SetResult>> SetPlans = new Dictionary<string, Queue<SetResult>>();
        internal readonly List<WriteCall> Writes = new List<WriteCall>();
        internal readonly List<IntPtr> Destroyed = new List<IntPtr>();
        internal int VcpReads;
        internal bool IncludeCapabilities;
        internal bool IncludeCurrentInput;
        internal bool EnumerationCompleted;

        public IList<MonitorRecord> Enumerate(bool includeCapabilities, bool includeCurrentInput)
        {
            IncludeCapabilities = includeCapabilities;
            IncludeCurrentInput = includeCurrentInput;
            List<MonitorRecord> copy = Monitors.Select(Clone).ToList();
            EnumerationCompleted = true;
            return copy;
        }

        public bool TryGetVcp(IntPtr handle, byte code, out uint current, out uint maximum)
        {
            VcpReads++;
            KeyValuePair<uint, uint> range;
            if (Ranges.TryGetValue(Key(handle, code), out range))
            {
                current = range.Key;
                maximum = range.Value;
                return true;
            }
            current = 0;
            maximum = 0;
            return false;
        }

        public bool TrySetVcp(IntPtr handle, byte code, uint value, out int nativeError)
        {
            Assert(EnumerationCompleted, "Writes must occur only after the complete inventory is acquired.");
            Writes.Add(new WriteCall { Handle = handle, Code = code, Value = value });
            Queue<SetResult> plan;
            SetResult result = SetPlans.TryGetValue(Key(handle, code), out plan) && plan.Count > 0
                ? plan.Dequeue() : new SetResult(true, 0);
            if (result.Exception != null) throw result.Exception;
            nativeError = result.Error;
            return result.Accepted;
        }

        public void Destroy(IntPtr handle) { Destroyed.Add(handle); }

        internal void Range(IntPtr handle, byte code, uint current, uint maximum)
        {
            Ranges[Key(handle, code)] = new KeyValuePair<uint, uint>(current, maximum);
        }

        internal void Plan(IntPtr handle, byte code, params SetResult[] results)
        {
            SetPlans[Key(handle, code)] = new Queue<SetResult>(results);
        }

        private static string Key(IntPtr handle, byte code) { return handle.ToInt64() + ":" + code; }

        private static MonitorRecord Clone(MonitorRecord source)
        {
            return new MonitorRecord {
                Index = source.Index,
                Position = source.Position,
                StableId = source.StableId,
                IdentityStatus = source.IdentityStatus,
                Manufacturer = source.Manufacturer,
                ProductCode = source.ProductCode,
                Model = source.Model,
                Serial = source.Serial,
                DevicePath = source.DevicePath,
                DisplayDevice = source.DisplayDevice,
                Description = source.Description,
                MonitorLeft = source.MonitorLeft,
                MonitorTop = source.MonitorTop,
                MonitorRight = source.MonitorRight,
                MonitorBottom = source.MonitorBottom,
                Handle = source.Handle,
                Capabilities = source.Capabilities,
                AdvertisedInputs = source.AdvertisedInputs,
                CurrentInputCode = source.CurrentInputCode,
                CurrentInputHex = source.CurrentInputHex,
                CurrentInputName = source.CurrentInputName,
                Topology = source.Topology
            };
        }
    }

    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();
    private static string testRoot;

    private static void Assert(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private static MonitorRecord Monitor(int index, string stableId, int left)
    {
        return new MonitorRecord {
            Index = index,
            StableId = stableId,
            IdentityStatus = "edid-serial",
            Model = "Test Panel " + index,
            Serial = "SERIAL" + index,
            DevicePath = "path-" + index,
            DisplayDevice = @"\\.\DISPLAY" + index,
            Description = "Physical Monitor " + index,
            MonitorLeft = left,
            MonitorTop = 0,
            MonitorRight = left + 1920,
            MonitorBottom = 1080,
            Handle = new IntPtr(index),
            AdvertisedInputs = new string[0]
        };
    }

    private static Dictionary<string, object> Request(string action)
    {
        return new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase) { { "action", action } };
    }

    private static string Config(string profileJson)
    {
        string path = Path.Combine(testRoot, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(path, "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":" + profileJson + "}}", new UTF8Encoding(false));
        return path;
    }

    private static Dictionary<string, object> ProfileResponse(MonitorEngine engine, string config, string monitorId)
    {
        Dictionary<string, object> request = Request("profile");
        request["profile"] = "other-pc";
        if (monitorId != null) request["monitorId"] = monitorId;
        return Json.Deserialize<Dictionary<string, object>>(engine.Execute(request, config));
    }

    private static object[] Results(Dictionary<string, object> response)
    {
        return ((IEnumerable)response["Results"]).Cast<object>().ToArray();
    }

    private static void StableIdentityAndRawInputArePreserved()
    {
        Assert(MonitorEngine.GetStableId("sam|1234|serial") == "id-a23a3e062e70ea200ab7", "Stable IDs must retain the script SHA-256 format.");
        Assert(MonitorEngine.GetPrimaryInputName(5) == "0x05", "Vendor input 0x05 must remain a raw code.");
        string legacyPath = MonitorIdentityReader.SelectLegacyDevicePath("enum-path", "display", "topology-path-a");
        string changedTopologyPath = MonitorIdentityReader.SelectLegacyDevicePath("enum-path", "display", "topology-path-b");
        Assert(legacyPath == "enum-path" && changedTopologyPath == legacyPath,
            "Topology metadata must not change the legacy connection-fallback identity material.");
        string hardware;
        string instance;
        Assert(MonitorIdentityReader.ParseDeviceInterface(@"\\?\DISPLAY#SAM1234#ABC&1#{guid}", out hardware, out instance), "A display interface path should parse.");
        Assert(hardware == "SAM1234" && instance == "ABC&1", "EDID lookup must use the exact hardware and instance components.");

        byte[] edid = new byte[128];
        int manufacturer = (19 << 10) | (1 << 5) | 13;
        edid[8] = (byte)(manufacturer >> 8); edid[9] = (byte)manufacturer;
        edid[10] = 0x34; edid[11] = 0x12;
        edid[54 + 3] = 0xFF;
        byte[] serial = Encoding.ASCII.GetBytes("EXACT-SERIAL ");
        Array.Copy(serial, 0, edid, 59, serial.Length);
        MonitorIdentity identity = MonitorIdentityReader.DecodeEdid(edid, "exact-path", "display", "fallback");
        Assert(identity.Manufacturer == "SAM" && identity.ProductCode == "1234" && identity.Serial == "EXACT-SERIAL",
            "EDID manufacturer, product, and descriptor serial should decode exactly.");
        Assert(identity.IdentityStatus == "edid-serial" && identity.StableMaterial == "sam|1234|exact-serial", "A serial identity should not include the volatile display name.");

        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-raw", 0));
        List<int> delays = new List<int>();
        MonitorEngine engine = new MonitorEngine(backend, delays.Add);
        Dictionary<string, object> response = ProfileResponse(engine, Config("{\"id-raw\":\"0x05\"}"), null);
        Assert((bool)response["Success"], "A raw input profile should succeed.");
        Assert(backend.Writes.Count == 1 && backend.Writes[0].Code == 0x60 && backend.Writes[0].Value == 0x05,
            "Input 0x05 must reach VCP 0x60 unchanged.");
        Dictionary<string, object> result = (Dictionary<string, object>)Results(response)[0];
        Assert((bool)result["ApiAccepted"] && !(bool)result["PhysicalVerified"], "API acceptance must not claim physical verification.");
    }

    private static void LightweightListAvoidsOptionalReads()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-list", 0));
        MonitorEngine engine = new MonitorEngine(backend, delegate(int ignored) { });
        object[] rows = Json.Deserialize<object[]>(engine.Execute(Request("list"), null));
        Assert(rows.Length == 1 && !backend.IncludeCapabilities && !backend.IncludeCurrentInput,
            "Default list must not request capabilities or current input.");
        Assert(backend.Writes.Count == 0 && backend.Destroyed.SequenceEqual(new[] { new IntPtr(1) }), "List must only enumerate and clean up handles.");

        FakeBackend detailed = new FakeBackend();
        detailed.Monitors.Add(Monitor(1, "id-list", 0));
        Dictionary<string, object> request = Request("list");
        request["includeCapabilities"] = true;
        request["includeCurrentInput"] = true;
        new MonitorEngine(detailed, delegate(int ignored) { }).Execute(request, null);
        Assert(detailed.IncludeCapabilities && detailed.IncludeCurrentInput, "Optional diagnostics reads should be explicitly forwarded.");
    }

    private static void TransientWritesRetryWithBounds()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-retry", 0));
        backend.Plan(new IntPtr(1), 0x60, new SetResult(false, 121), new SetResult(false, 170), new SetResult(true, 0));
        List<int> delays = new List<int>();
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delays.Add), Config("{\"id-retry\":\"hdmi1\"}"), null);
        Assert((bool)response["Success"] && backend.Writes.Count == 3, "Transient failures should retry through success.");
        Assert(delays.SequenceEqual(new[] { 100, 250 }), "Retries must use the bounded 100/250 ms delays.");
        Dictionary<string, object> result = (Dictionary<string, object>)Results(response)[0];
        Assert(Convert.ToInt32(result["AttemptCount"], CultureInfo.InvariantCulture) == 3, "Attempt count should include retries.");

        FakeBackend permanent = new FakeBackend();
        permanent.Monitors.Add(Monitor(1, "id-stop", 0));
        permanent.Plan(new IntPtr(1), 0x60, new SetResult(false, 5), new SetResult(true, 0));
        Dictionary<string, object> failed = ProfileResponse(new MonitorEngine(permanent, delegate(int ignored) { }), Config("{\"id-stop\":\"hdmi1\"}"), null);
        Assert(!(bool)failed["Success"] && permanent.Writes.Count == 1, "A non-transient error must fail without retrying.");
    }

    private static void AmbiguityFailsClosedAndCleansUp()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-duplicate", 0));
        backend.Monitors.Add(Monitor(2, "id-duplicate", 1920));
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }),
            Config("{\"all\":\"hdmi1\"}"), null);
        Assert(!(bool)response["Success"] && backend.Writes.Count == 0, "An all-monitor plan must reject ambiguous physical identities.");
        Assert(backend.Destroyed.Count == 2, "Every acquired physical handle must be cleaned up on ambiguity.");
        Assert(Convert.ToString(response["Error"]).IndexOf("ambiguous", StringComparison.OrdinalIgnoreCase) >= 0, "The ambiguity should be actionable.");
    }

    private static void EntirePlanIsValidatedBeforeWrites()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-one", 0));
        backend.Monitors.Add(Monitor(2, "id-two", 1920));
        string config = Config("{\"id-one\":\"hdmi1\",\"id-two\":{\"brightness\":50}}");
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }), config, null);
        Assert(!(bool)response["Success"] && backend.Writes.Count == 0, "A bad late range must prevent every write in the plan.");
        Assert(backend.Destroyed.Count == 2, "Prevalidation failures must still close all handles.");

        FakeBackend invalid = new FakeBackend();
        invalid.Monitors.Add(Monitor(1, "id-one", 0));
        invalid.Monitors.Add(Monitor(2, "id-two", 1920));
        response = ProfileResponse(new MonitorEngine(invalid, delegate(int ignored) { }),
            Config("{\"id-one\":\"hdmi1\",\"id-two\":\"not-an-input\"}"), null);
        Assert(!(bool)response["Success"] && invalid.Writes.Count == 0, "A bad late input must prevent every write in the plan.");

        FakeBackend unused = new FakeBackend();
        unused.Monitors.Add(Monitor(1, "id-one", 0));
        string invalidUnused = Path.Combine(testRoot, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(invalidUnused,
            "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":{\"id-one\":\"hdmi1\",\"id-missing\":\"0x100\"}}}",
            new UTF8Encoding(false));
        response = ProfileResponse(new MonitorEngine(unused, delegate(int ignored) { }), invalidUnused, "id-one");
        Assert(!(bool)response["Success"] && unused.Writes.Count == 0,
            "The complete configuration must validate before a selected-monitor filter skips unused assignments.");
    }

    private static void SceneValuesNormalizeAndPartialResultsSurvive()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-scene", 0));
        backend.Range(new IntPtr(1), 0x10, 0, 1000);
        backend.Range(new IntPtr(1), 0x62, 0, 255);
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }),
            Config("{\"id-scene\":{\"brightness\":33,\"volume\":50}}"), null);
        Assert((bool)response["Success"] && backend.Writes.Count == 2, "A brightness/volume scene should produce two operations.");
        Assert(backend.Writes[0].Code == 0x10 && backend.Writes[0].Value == 330, "Brightness should normalize against the reported maximum.");
        Assert(backend.Writes[1].Code == 0x62 && backend.Writes[1].Value == 128, "Volume should use midpoint-to-even normalization.");

        FakeBackend partial = new FakeBackend();
        partial.Monitors.Add(Monitor(1, "id-partial", 0));
        partial.Range(new IntPtr(1), 0x10, 0, 100);
        partial.Plan(new IntPtr(1), 0x60, new SetResult(false, 5));
        response = ProfileResponse(new MonitorEngine(partial, delegate(int ignored) { }),
            Config("{\"id-partial\":{\"input\":\"hdmi1\",\"brightness\":40}}"), null);
        Assert(!(bool)response["Success"] && Results(response).Length == 2 && partial.Writes.Count == 2,
            "All prevalidated operations should run and preserve partial results.");
        Dictionary<string, object> second = (Dictionary<string, object>)Results(response)[1];
        Assert((bool)second["ApiAccepted"], "A later successful operation must remain visible after an earlier failure.");

        FakeBackend exceptional = new FakeBackend();
        exceptional.Monitors.Add(Monitor(1, "id-exception", 0));
        exceptional.Range(new IntPtr(1), 0x10, 0, 100);
        exceptional.Plan(new IntPtr(1), 0x10, new SetResult(new InvalidOperationException("simulated driver exception")));
        response = ProfileResponse(new MonitorEngine(exceptional, delegate(int ignored) { }),
            Config("{\"id-exception\":{\"input\":\"hdmi1\",\"brightness\":40}}"), null);
        Assert(!(bool)response["Success"] && Results(response).Length == 2,
            "A backend exception must preserve earlier accepted results and produce a failed row.");
        Dictionary<string, object> first = (Dictionary<string, object>)Results(response)[0];
        second = (Dictionary<string, object>)Results(response)[1];
        Assert((bool)first["ApiAccepted"] && !(bool)second["ApiAccepted"] &&
            Convert.ToString(second["Error"]).Contains("simulated driver exception"),
            "Backend exception details should be attached to only the failed operation.");
    }

    private static void FilterSkipsMissingUnrelatedTargets()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-selected", 0));
        string config = Config("{\"id-selected\":\"hdmi1\",\"id-not-connected\":\"displayport1\"}");
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }), config, "id-selected");
        Assert((bool)response["Success"] && backend.Writes.Count == 1, "A selected-monitor retry must ignore unrelated missing targets.");
    }

    private static string SerialConfig(string monitorsJson)
    {
        string path = Path.Combine(testRoot, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(path, "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":{\"id-stale\":\"hdmi1\"}},\"monitors\":" + monitorsJson + "}", new UTF8Encoding(false));
        return path;
    }

    private static string SavedMonitor(string serial, string model, string status)
    {
        return "{\"serial\":" + Json.Serialize(serial) + ",\"model\":" + Json.Serialize(model) + ",\"identityStatus\":" + Json.Serialize(status) + "}";
    }

    // Must agree with the saved-serial cases in Test-Engine.ps1.
    private static void SavedSerialResolvesChangedStableId()
    {
        FakeBackend backend = new FakeBackend();
        backend.Monitors.Add(Monitor(1, "id-one", 0));
        backend.Monitors.Add(Monitor(2, "id-two", 1920));
        string config = SerialConfig("{\"id-stale\":" + SavedMonitor("SERIAL2", "Test Panel 2", "edid-serial") + "}");
        Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }), config, null);
        Assert((bool)response["Success"] && backend.Writes.Count == 1 && backend.Writes[0].Handle == new IntPtr(2),
            "A changed stable ID should resolve by its saved serial. " + Convert.ToString(response["Error"]));
        Assert(Convert.ToString(((Dictionary<string, object>)Results(response)[0])["StableId"]) == "id-two", "The result should report the live stable ID.");

        FakeBackend filtered = new FakeBackend();
        filtered.Monitors.Add(Monitor(1, "id-one", 0));
        filtered.Monitors.Add(Monitor(2, "id-two", 1920));
        response = ProfileResponse(new MonitorEngine(filtered, delegate(int ignored) { }), config, "id-stale");
        Assert((bool)response["Success"] && filtered.Writes.Count == 1 && filtered.Writes[0].Handle == new IntPtr(2),
            "A selected retry by the saved ID should use the serial fallback.");

        string[] refusals = {
            "{\"id-stale\":" + SavedMonitor("SERIAL2", "Other Model", "edid-serial") + "}",
            "{\"id-stale\":" + SavedMonitor("SERIAL2", "Test Panel 2", "connection-fallback") + "}",
            "{\"id-stale\":" + SavedMonitor("SERIAL2", "Test Panel 2", "edid-serial") + ",\"id-two\":" + SavedMonitor("SERIAL2", "Test Panel 2", "edid-serial") + "}",
            "{\"id-stale\":" + SavedMonitor("SERIAL9", "Test Panel 9", "edid-serial") + "}"
        };
        foreach (string monitors in refusals)
        {
            FakeBackend refused = new FakeBackend();
            refused.Monitors.Add(Monitor(1, "id-one", 0));
            refused.Monitors.Add(Monitor(2, "id-two", 1920));
            response = ProfileResponse(new MonitorEngine(refused, delegate(int ignored) { }), SerialConfig(monitors), null);
            Assert(!(bool)response["Success"] && refused.Writes.Count == 0 &&
                Convert.ToString(response["Error"]).Contains("was not found"), "Serial fallback must be refused for " + monitors);
        }

        FakeBackend shared = new FakeBackend();
        MonitorRecord first = Monitor(1, "id-shared", 0);
        MonitorRecord second = Monitor(2, "id-shared", 1920);
        first.Serial = second.Serial = "SERIAL-SHARED";
        first.Model = second.Model = "Shared Panel";
        shared.Monitors.Add(first);
        shared.Monitors.Add(second);
        response = ProfileResponse(new MonitorEngine(shared, delegate(int ignored) { }),
            SerialConfig("{\"id-stale\":" + SavedMonitor("SERIAL-SHARED", "Shared Panel", "edid-serial") + "}"), null);
        Assert(!(bool)response["Success"] && shared.Writes.Count == 0 &&
            Convert.ToString(response["Error"]).Contains("ambiguous"), "A serial shared by two live monitors must fail closed.");

        // H2: live monitor filter must match a stale profile assignment via saved serial, while skipping unrelated missing targets.
        string mixedConfigPath = Path.Combine(testRoot, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(mixedConfigPath,
            "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":{\"id-stale\":\"hdmi1\",\"id-other\":\"dp1\"}}," +
            "\"monitors\":{\"id-stale\":" + SavedMonitor("SERIAL2", "Test Panel 2", "edid-serial") + ",\"id-other\":" + SavedMonitor("SERIAL9", "Missing Panel", "edid-serial") + "}}",
            new UTF8Encoding(false));
        foreach (string liveFilter in new[] { "id-two", "2", "right" })
        {
            FakeBackend liveFiltered = new FakeBackend();
            liveFiltered.Monitors.Add(Monitor(1, "id-one", 0));
            liveFiltered.Monitors.Add(Monitor(2, "id-two", 1920));
            response = ProfileResponse(new MonitorEngine(liveFiltered, delegate(int ignored) { }), mixedConfigPath, liveFilter);
            Assert((bool)response["Success"] && liveFiltered.Writes.Count == 1 && liveFiltered.Writes[0].Handle == new IntPtr(2),
                "Filter '" + liveFilter + "' must resolve stale profile entry via saved serial.");
        }

        FakeBackend unrelatedFilter = new FakeBackend();
        unrelatedFilter.Monitors.Add(Monitor(1, "id-one", 0));
        unrelatedFilter.Monitors.Add(Monitor(2, "id-two", 1920));
        string splitConfigPath = Path.Combine(testRoot, Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(splitConfigPath,
            "{\"schemaVersion\":2,\"profiles\":{\"other-pc\":{\"id-one\":\"dp1\",\"id-stale\":\"hdmi1\"}}," +
            "\"monitors\":{\"id-stale\":" + SavedMonitor("SERIAL2", "Test Panel 2", "edid-serial") + "}}",
            new UTF8Encoding(false));
        response = ProfileResponse(new MonitorEngine(unrelatedFilter, delegate(int ignored) { }), splitConfigPath, "id-one");
        Assert((bool)response["Success"] && unrelatedFilter.Writes.Count == 1 && unrelatedFilter.Writes[0].Handle == new IntPtr(1),
            "Filtering for id-one must skip a saved-serial assignment belonging to id-two.");

        // H2 ambiguity: two live monitors with distinct StableIds sharing the saved serial/model must fail closed even when filtering by one live ID.
        FakeBackend distinctStableSameSerial = new FakeBackend();
        MonitorRecord dupA = Monitor(1, "id-two-a", 0);
        MonitorRecord dupB = Monitor(2, "id-two-b", 1920);
        dupA.Serial = dupB.Serial = "SERIAL-DUP";
        dupA.Model = dupB.Model = "Dup Panel";
        distinctStableSameSerial.Monitors.Add(dupA);
        distinctStableSameSerial.Monitors.Add(dupB);
        response = ProfileResponse(new MonitorEngine(distinctStableSameSerial, delegate(int ignored) { }),
            SerialConfig("{\"id-stale\":" + SavedMonitor("SERIAL-DUP", "Dup Panel", "edid-serial") + "}"), "id-two-a");
        Assert(!(bool)response["Success"] && distinctStableSameSerial.Writes.Count == 0 &&
            Convert.ToString(response["Error"]).Contains("ambiguous"),
            "H2 filter must fail closed when a saved-serial target matches multiple live monitors.");
    }

    private static void DuplicateTargetsAreRejectedBeforeAnyVcpRead()
    {
        string[] duplicateConfigs = {
            "{\"1\":\"hdmi1\",\"left\":\"dp1\"}",
            "{\"all\":\"hdmi1\",\"left\":\"dp1\"}",
            "{\"id-one\":\"hdmi1\",\"1\":{\"input\":\"dp1\"}}"
        };
        foreach (string profileJson in duplicateConfigs)
        {
            FakeBackend backend = new FakeBackend();
            backend.Monitors.Add(Monitor(1, "id-one", 0));
            backend.Monitors.Add(Monitor(2, "id-two", 1920));
            Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }), Config(profileJson), null);
            Assert(!(bool)response["Success"] && backend.VcpReads == 0 && backend.Writes.Count == 0 &&
                Convert.ToString(response["Error"]).Contains("assigned more than once for input; no writes were attempted"),
                "Duplicate input assignments must fail before any VCP read or write for " + profileJson);
        }

        FakeBackend dupBrightness = new FakeBackend();
        dupBrightness.Monitors.Add(Monitor(1, "id-one", 0));
        dupBrightness.Monitors.Add(Monitor(2, "id-two", 1920));
        dupBrightness.Range(new IntPtr(1), 0x10, 0, 100);
        Dictionary<string, object> brightResp = ProfileResponse(new MonitorEngine(dupBrightness, delegate(int ignored) { }),
            Config("{\"1\":{\"brightness\":30},\"left\":{\"brightness\":60}}"), null);
        Assert(!(bool)brightResp["Success"] && dupBrightness.VcpReads == 0 && dupBrightness.Writes.Count == 0 &&
            Convert.ToString(brightResp["Error"]).Contains("assigned more than once for brightness; no writes were attempted"),
            "Duplicate brightness assignments must fail before any VCP read or write.");

        FakeBackend dupVolume = new FakeBackend();
        dupVolume.Monitors.Add(Monitor(1, "id-one", 0));
        dupVolume.Monitors.Add(Monitor(2, "id-two", 1920));
        dupVolume.Range(new IntPtr(1), 0x62, 0, 100);
        Dictionary<string, object> volResp = ProfileResponse(new MonitorEngine(dupVolume, delegate(int ignored) { }),
            Config("{\"1\":{\"volume\":10},\"left\":{\"volume\":20}}"), null);
        Assert(!(bool)volResp["Success"] && dupVolume.VcpReads == 0 && dupVolume.Writes.Count == 0 &&
            Convert.ToString(volResp["Error"]).Contains("assigned more than once for volume; no writes were attempted"),
            "Duplicate volume assignments must fail before any VCP read or write.");

        FakeBackend distinctFeatures = new FakeBackend();
        distinctFeatures.Monitors.Add(Monitor(1, "id-one", 0));
        distinctFeatures.Monitors.Add(Monitor(2, "id-two", 1920));
        distinctFeatures.Range(new IntPtr(1), 0x10, 0, 100);
        Dictionary<string, object> okResp = ProfileResponse(new MonitorEngine(distinctFeatures, delegate(int ignored) { }),
            Config("{\"left\":\"hdmi1\",\"1\":{\"brightness\":40}}"), null);
        Assert((bool)okResp["Success"] && distinctFeatures.VcpReads == 1 && distinctFeatures.Writes.Count == 2,
            "Distinct VCP codes across separate assignments for the same monitor must succeed.");

        FakeBackend lateInvalid = new FakeBackend();
        lateInvalid.Monitors.Add(Monitor(1, "id-one", 0));
        lateInvalid.Monitors.Add(Monitor(2, "id-two", 1920));
        lateInvalid.Range(new IntPtr(1), 0x10, 0, 100);
        Dictionary<string, object> badLateResp = ProfileResponse(new MonitorEngine(lateInvalid, delegate(int ignored) { }),
            Config("{\"id-one\":{\"brightness\":50},\"id-two\":\"not-an-input\"}"), null);
        Assert(!(bool)badLateResp["Success"] && lateInvalid.VcpReads == 0 && lateInvalid.Writes.Count == 0,
            "Two-pass BuildPlan must validate all inputs before querying any VCP range.");

        FakeBackend lateDup = new FakeBackend();
        lateDup.Monitors.Add(Monitor(1, "id-one", 0));
        lateDup.Monitors.Add(Monitor(2, "id-two", 1920));
        lateDup.Range(new IntPtr(1), 0x10, 0, 100);
        Dictionary<string, object> badLateDup = ProfileResponse(new MonitorEngine(lateDup, delegate(int ignored) { }),
            Config("{\"id-one\":{\"brightness\":50},\"2\":\"hdmi1\",\"right\":\"dp1\"}"), null);
        Assert(!(bool)badLateDup["Success"] && lateDup.VcpReads == 0 && lateDup.Writes.Count == 0,
            "Two-pass BuildPlan must detect late duplicates before querying earlier VCP ranges.");
    }

    private static void StrictInputAndPercentageValidationMatchesContract()
    {
        string[] rejectedInputs = { "+15", "0015", " 15 ", " hdmi1 ", "hdmi1\n", "256", "-1", "0x100", "" };
        foreach (string badInput in rejectedInputs)
        {
            string rawJson = "{\"profiles\":{\"other-pc\":{\"id-strict\":" + Json.Serialize(badInput) + "}}}";
            bool validateFailed = false;
            try { WorkerConfiguration.Validate(Json.Deserialize<Dictionary<string, object>>(rawJson)); }
            catch (InvalidDataException) { validateFailed = true; }
            Assert(validateFailed, "WorkerConfiguration.Validate must reject input " + Json.Serialize(badInput));

            FakeBackend backend = new FakeBackend();
            backend.Monitors.Add(Monitor(1, "id-strict", 0));
            Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }),
                Config("{\"id-strict\":" + Json.Serialize(badInput) + "}"), null);
            Assert(!(bool)response["Success"] && backend.Writes.Count == 0,
                "MonitorEngine must reject input " + Json.Serialize(badInput));
        }

        object[] rejectedPercents = { "+50", "-1", "1.5", " 50 ", "101", "50\n", -1, 101 };
        foreach (object badPercent in rejectedPercents)
        {
            foreach (string field in new[] { "brightness", "volume" })
            {
                string rawJson = "{\"profiles\":{\"other-pc\":{\"id-strict\":{\"" + field + "\":" + Json.Serialize(badPercent) + "}}}}";
                bool validateFailed = false;
                try { WorkerConfiguration.Validate(Json.Deserialize<Dictionary<string, object>>(rawJson)); }
                catch (InvalidDataException) { validateFailed = true; }
                Assert(validateFailed, "WorkerConfiguration.Validate must reject " + field + " " + Json.Serialize(badPercent));

                FakeBackend backend = new FakeBackend();
                backend.Monitors.Add(Monitor(1, "id-strict", 0));
                backend.Range(new IntPtr(1), field == "brightness" ? (byte)0x10 : (byte)0x62, 0, 100);
                Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }),
                    Config("{\"id-strict\":{\"" + field + "\":" + Json.Serialize(badPercent) + "}}"), null);
                Assert(!(bool)response["Success"] && backend.VcpReads == 0 && backend.Writes.Count == 0,
                    "MonitorEngine must reject " + field + " " + Json.Serialize(badPercent) + " before any VCP read.");
            }
        }

        string[] acceptedInputs = { "0=0", "17=17", "255=255", "015=15", "hdmi1=17", "displayport1=15" };
        HexInputSpellingsMatchScriptEngine(acceptedInputs);

        FakeBackend brightOk = new FakeBackend();
        brightOk.Monitors.Add(Monitor(1, "id-strict", 0));
        brightOk.Range(new IntPtr(1), 0x10, 0, 100);
        Dictionary<string, object> okBright = ProfileResponse(new MonitorEngine(brightOk, delegate(int ignored) { }),
            Config("{\"id-strict\":{\"brightness\":\"030\"}}"), null);
        Assert((bool)okBright["Success"] && brightOk.Writes.Count == 1 && brightOk.Writes[0].Value == 30,
            "Three-digit ASCII brightness '030' must remain valid.");
    }

    private static void ActiveDisplayDeviceSlotSelection()
    {
        MonitorIdentityReader.EnumDisplayDevicesProc mixedEntries = delegate(string dev, uint num, ref MonitorIdentityReader.DisplayDevice info, uint flags)
        {
            Assert(info.cb > 0 && flags == 1, "EnumDisplayDevices must initialize cb and use EDD_GET_DEVICE_INTERFACE_NAME.");
            if (num == 0)
            {
                info.StateFlags = 0;
                info.DeviceID = @"\\?\DISPLAY#OLD0000#1#{guid}";
                info.DeviceString = "Inactive Old";
                return true;
            }
            if (num == 1)
            {
                info.StateFlags = 1;
                info.DeviceID = @"\\?\DISPLAY#SAM0001#2#{guid}";
                info.DeviceString = "Active Slot 0";
                return true;
            }
            if (num == 2)
            {
                info.StateFlags = 1;
                info.DeviceID = @"\\?\DISPLAY#SAM0002#3#{guid}";
                info.DeviceString = "Active Slot 1";
                return true;
            }
            return false;
        };

        MonitorIdentity slot0 = MonitorIdentityReader.GetIdentity(@"\\.\DISPLAY1", "Fallback", null, null, 0, mixedEntries);
        Assert(slot0.DevicePath == @"\\?\DISPLAY#SAM0001#2#{guid}" && slot0.Model == "Active Slot 0",
            "Slot 0 must skip inactive devNum 0 and pick the first active entry.");
        MonitorIdentity slot1 = MonitorIdentityReader.GetIdentity(@"\\.\DISPLAY1", "Fallback", null, null, 1, mixedEntries);
        Assert(slot1.DevicePath == @"\\?\DISPLAY#SAM0002#3#{guid}" && slot1.Model == "Active Slot 1",
            "Slot 1 must pick the second active entry.");
        MonitorIdentity outOfRange = MonitorIdentityReader.GetIdentity(@"\\.\DISPLAY1", "Fallback", null, null, 5, mixedEntries);
        Assert(outOfRange.DevicePath == @"\\?\DISPLAY#SAM0001#2#{guid}",
            "Out-of-range slot must fall back to the first active entry.");

        MonitorIdentityReader.EnumDisplayDevicesProc inactiveOnly = delegate(string dev, uint num, ref MonitorIdentityReader.DisplayDevice info, uint flags)
        {
            if (num == 0)
            {
                info.StateFlags = 0;
                info.DeviceID = @"\\?\DISPLAY#OLD0000#1#{guid}";
                info.DeviceString = "Inactive First";
                return true;
            }
            if (num == 1)
            {
                info.StateFlags = 0;
                info.DeviceID = @"\\?\DISPLAY#OLD0001#2#{guid}";
                info.DeviceString = "Inactive Second";
                return true;
            }
            return false;
        };

        MonitorIdentity fallbackFirst = MonitorIdentityReader.GetIdentity(@"\\.\DISPLAY1", "Fallback", null, null, 1, inactiveOnly);
        Assert(fallbackFirst.DevicePath == @"\\?\DISPLAY#OLD0000#1#{guid}" && fallbackFirst.Model == "Inactive First",
            "When zero entries are active, GetIdentity must fall back to devNum 0.");

        MonitorIdentityReader.EnumDisplayDevicesProc none = delegate(string dev, uint num, ref MonitorIdentityReader.DisplayDevice info, uint flags)
        {
            return false;
        };
        MonitorIdentity noDevice = MonitorIdentityReader.GetIdentity(@"\\.\DISPLAY9", "Fallback Desc", null, null, 0, none);
        Assert(noDevice.DevicePath == @"\\.\DISPLAY9" && noDevice.Model == "Fallback Desc",
            "When EnumDisplayDevices returns no entries, GetIdentity must fall back to displayDevice and description.");
    }

    // Each pair is "spelling=code", where code is what Switch-MonitorInput.ps1 resolves for that spelling.
    private static void HexInputSpellingsMatchScriptEngine(IEnumerable<string> pairs)
    {
        foreach (string pair in pairs)
        {
            int split = pair.LastIndexOf('=');
            string spelling = pair.Substring(0, split);
            uint expected = UInt32.Parse(pair.Substring(split + 1), CultureInfo.InvariantCulture);
            WorkerConfiguration.Validate(Json.Deserialize<Dictionary<string, object>>(
                "{\"profiles\":{\"other-pc\":{\"id-hex\":" + Json.Serialize(spelling) + "}}}"));
            FakeBackend backend = new FakeBackend();
            backend.Monitors.Add(Monitor(1, "id-hex", 0));
            Dictionary<string, object> response = ProfileResponse(new MonitorEngine(backend, delegate(int ignored) { }),
                Config("{\"id-hex\":" + Json.Serialize(spelling) + "}"), null);
            Assert((bool)response["Success"] && backend.Writes.Count == 1 && backend.Writes[0].Code == 0x60 && backend.Writes[0].Value == expected,
                "Input '" + spelling + "' must resolve to " + expected + " in both engines. " + Convert.ToString(response["Error"]));
        }
    }

    internal static int Main(string[] args)
    {
        testRoot = Path.Combine(Path.GetTempPath(), "monitor-tools-compiled-engine-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(testRoot);
            HexInputSpellingsMatchScriptEngine(new[] { "0x05=5", "0X05=5", "0X1b=27", "0XFF=255", "0Xa=10" });
            if (args.Length == 2 && args[0] == "--script-input-codes") HexInputSpellingsMatchScriptEngine(args[1].Split('|'));
            StableIdentityAndRawInputArePreserved();
            LightweightListAvoidsOptionalReads();
            TransientWritesRetryWithBounds();
            AmbiguityFailsClosedAndCleansUp();
            EntirePlanIsValidatedBeforeWrites();
            SceneValuesNormalizeAndPartialResultsSurvive();
            FilterSkipsMissingUnrelatedTargets();
            SavedSerialResolvesChangedStableId();
            DuplicateTargetsAreRejectedBeforeAnyVcpRead();
            StrictInputAndPercentageValidationMatchesContract();
            ActiveDisplayDeviceSlotSelection();
            Console.WriteLine("PASS: compiled engine identity, planning, retries, results, and cleanup.");
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
            return 1;
        }
        finally
        {
            try { if (Directory.Exists(testRoot)) Directory.Delete(testRoot, true); } catch { }
        }
    }
}
