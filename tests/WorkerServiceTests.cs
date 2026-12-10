using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using MonitorTools.Engine;

internal static class WorkerServiceTests
{
    private static int assertions;
    private static void Assert(bool condition, string message) { assertions++; if (!condition) throw new Exception(message); }
    private static void Throws(Action action, string message)
    {
        bool threw = false; try { action(); } catch { threw = true; }
        Assert(threw, message);
    }
    private static Dictionary<string, object> Object(string json) { return WorkerConfiguration.Json().DeserializeObject(json) as Dictionary<string, object>; }
    private static int Main(string[] args)
    {
        string root = Path.Combine(Path.GetTempPath(), "monitor-tools-worker-service-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            string path = Path.Combine(root, "profiles.json");
            File.WriteAllText(Path.Combine(root, "config-path.txt"), path);
            var config = Object("{\"schemaVersion\":2,\"profiles\":{\"this-pc\":{\"left\":\"0x05\",\"center\":{\"input\":\"dp1\",\"brightness\":42,\"volume\":0}}},\"calibration\":{\"left\":{\"status\":\"verified\"}},\"settings\":{\"custom\":true}}");
            WorkerConfiguration.Save(config, path);
            string original = File.ReadAllText(path);
            Assert(WorkerConfiguration.ConfigPath(root) == path, "Absolute installed config pointer preserved");
            WorkerConfiguration.Save(config, path);
            Assert(Directory.GetFiles(root, "*.bak").Length == 1, "Save backs up existing config");
            Assert(File.ReadAllText(Directory.GetFiles(root, "*.bak")[0]) == original, "Backup preserves original bytes");
            Assert(File.ReadAllText(path) == original, "Save preserves metadata and tested 0x05 input");
            foreach (string invalid in new[] {
                "{\"schemaVersion\":99,\"profiles\":{\"work\":{\"left\":\"dp1\"}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"brightness\":101}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"volume\":1.5}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"unknown\":5}}}}",
                "{\"profiles\":{\"work\":{\"left\":\"0x100\"}}}",
                "{\"profiles\":{\"work\":{\"left\":\"+15\"}}}",
                "{\"profiles\":{\"work\":{\"left\":\"0015\"}}}",
                "{\"profiles\":{\"work\":{\"left\":\" 15 \"}}}",
                "{\"profiles\":{\"work\":{\"left\":\" hdmi1 \"}}}",
                "{\"profiles\":{\"work\":{\"left\":\"hdmi1\\n\"}}}",
                "{\"profiles\":{\"work\":{\"left\":\"256\"}}}",
                "{\"profiles\":{\"work\":{\"left\":\"\"}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"brightness\":\"+50\"}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"brightness\":\" 50 \"}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"brightness\":-1}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"volume\":\"+10\"}}}}",
                "{\"profiles\":{\"work\":{\"left\":{\"volume\":\"50\\n\"}}}}",
                "{\"profiles\":{\"work\":{\"left\":null}}}",
                "{\"profiles\":{\"work\":{\"left\":{}}}}",
                "{\"profiles\":{}}"
            }) Throws(delegate { WorkerConfiguration.Save(Object(invalid), path); }, "Invalid config must fail before saving: " + invalid);
            Assert(File.ReadAllText(path) == original && Directory.GetFiles(root, "*.bak").Length == 1, "Invalid saves leave file and backup count unchanged");
            WorkerConfiguration.Validate(Object("{\"profiles\":{\"legacy\":{\"all\":17}}}"));
            WorkerConfiguration.Validate(Object("{\"profiles\":{\"legacy\":{\"all\":\"015\",\"left\":{\"brightness\":\"030\",\"volume\":0}}}}"));
            WorkerConfiguration.Validate(Object("{\"profiles\":{\"legacy\":{\"all\":\"0\",\"left\":\"255\"}}}"));
            File.WriteAllText(Path.Combine(root, "config-path.txt"), "relative.json");
            Throws(delegate { WorkerConfiguration.ConfigPath(root); }, "Reject relative installed pointer");
            File.WriteAllText(Path.Combine(root, "config-path.txt"), path);

            // Constructing an engine does not enumerate or write hardware. Only ping/save are dispatched.
            var service = new WorkerService(root, new MonitorEngine());
            var ping = Object(service.Handle("{\"id\":\"a\",\"action\":\"ping\"}"));
            Assert((bool)ping["success"] && (string)ping["id"] == "a", "Ping echoes correlation ID");
            Assert(!(bool)Object(service.Handle("{"))["success"], "Malformed request returns failure");
            Assert(!(bool)Object(service.Handle("{\"action\":\"saveConfig\"}"))["success"], "Missing ID fails without mutation");
            Assert(!(bool)Object(service.Handle("{\"id\":\"bad\",\"action\":\"unknown\"}"))["success"], "Unknown action fails");
            Assert((bool)Object(service.Handle("{\"id\":\"again\",\"action\":\"ping\"}"))["success"], "Application failures do not break subsequent requests");
            Assert(WorkerProgram.ReadRequest(new StringReader("{\"id\":1}\r\n")) == "{\"id\":1}", "CRLF framing");
            Assert(WorkerProgram.ReadRequest(new StringReader("")) == null, "EOF closes worker");
            Throws(delegate { WorkerProgram.ReadRequest(new StringReader("partial")); }, "Truncated frame fails");
            Throws(delegate { WorkerProgram.ReadRequest(new StringReader(new string('x', 1024 * 1024 + 1))); }, "Oversized frame bounded");
            Assert(WorkerProgram.ReadRequest(new StringReader((char)0xFEFF + "{\"id\":1}\n")) == "{\"id\":1}", "BOM-prefixed first frame is stripped");
            // Same decoding as the worker's Console.In: UTF-8 without BOM detection, so EF BB BF arrives as U+FEFF.
            byte[] framed = new byte[] { 0xEF, 0xBB, 0xBF }.Concat(Encoding.UTF8.GetBytes("{\"id\":\"b\",\"action\":\"ping\"}\n{\"id\":\"c\"}\n")).ToArray();
            using (var reader = new StreamReader(new MemoryStream(framed), new UTF8Encoding(false), false))
            {
                string first = WorkerProgram.ReadRequest(reader);
                Assert(first == "{\"id\":\"b\",\"action\":\"ping\"}", "BOM bytes before the first frame are ignored");
                Assert((string)Object(service.Handle(first))["id"] == "b", "BOM-prefixed request keeps its correlation ID");
                Assert(WorkerProgram.ReadRequest(reader) == "{\"id\":\"c\"}", "Frames after a BOM are unchanged");
            }
            TestBackupPruning(root);
            TestExpectedConfigHashSaves(root, service);

            var privateDocument = Object("{\"monitors\":[{\"StableId\":\"id-0123456789abcdefabcd\",\"Serial\":\"SERIAL-$SECRET\",\"Topology\":{\"AdapterPath\":\"GPU-SECRET\",\"MonitorPath\":\"DISPLAY-SECRET\"}}],\"profiles\":{\"work\":{\"id-0123456789abcdefabcd\":\"0x05\"}},\"Error\":\"serial-$secret gpu-secret display-secret c:/private/profile$.json machine$name\"}");
            var protector = new DiagnosticProtector(new[] { "C:/Private/Profile$.json", "MACHINE$NAME" });
            protector.Collect(privateDocument);
            string redacted = WorkerConfiguration.Json().Serialize(protector.Protect(privateDocument));
            Assert(redacted.IndexOf("secret", StringComparison.OrdinalIgnoreCase) < 0 && !redacted.Contains("id-0123") &&
                redacted.IndexOf("C:/private", StringComparison.OrdinalIgnoreCase) < 0 && redacted.IndexOf("machine$name", StringComparison.OrdinalIgnoreCase) < 0,
                "Diagnostic values, keys and differently-cased free-text errors are redacted");
            Assert(redacted.Contains("monitor-1") && redacted.Contains("0x05"), "Anonymous profile/monitor relationships remain usable");

            string oldLog = Environment.GetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY");
            try
            {
                string logs = Path.Combine(root, "logs"); Directory.CreateDirectory(logs);
                Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", logs);
                File.WriteAllText(Path.Combine(logs, "operation-user-note.json"), "preserve");
                for (int i = 0; i < 102; i++) WorkerDiagnostics.Log(Object("{\"action\":\"profile\",\"profile\":\"work\"}"), path, DateTime.UtcNow, false,
                    "{\"Success\":false,\"Results\":[{\"OperationId\":\"test-operation\",\"Status\":\"Failed\"}]}", "injected failure");
                Assert(Directory.GetFiles(logs).Length == 101, "Log rotation retains 100 owned files and unowned notes");
                string log = File.ReadAllText(Directory.GetFiles(logs).First(f => !f.EndsWith("operation-user-note.json")));
                Assert(log.Contains("test-operation") && log.Contains("Failed"), "Partial results survive in operation log");
                TestThaiCultureAndLockedLogRotation(root, path);
            }
            finally { Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", oldLog); }

            if (args.Length == 1) TestProcess(root, args[0]);
            Console.WriteLine("PASS: " + assertions + " worker protocol, configuration, privacy, logging, and lifecycle assertions");
            return 0;
        }
        catch (Exception ex) { Console.Error.WriteLine(ex); return 1; }
        finally
        {
            string expected = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            if (!Path.GetFullPath(root).StartsWith(expected, StringComparison.OrdinalIgnoreCase) || !Path.GetFileName(root).StartsWith("monitor-tools-worker-service-")) throw new Exception("Unsafe test cleanup");
            Directory.Delete(root, true);
        }
    }

    private static void TestBackupPruning(string root)
    {
        string directory = Path.Combine(root, "prune"); Directory.CreateDirectory(directory);
        string path = Path.Combine(directory, "profiles.json");
        var config = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"0x05\"}}}");
        WorkerConfiguration.Save(config, path);
        var fakes = new List<string>();
        for (int i = 0; i < 25; i++)
        {
            string fake = Path.Combine(directory, "profiles.json.20200101-0000" + i.ToString("00") + "-" + Guid.NewGuid().ToString("N") + ".bak");
            File.WriteAllText(fake, "old " + i); fakes.Add(fake);
        }
        string[] unrelated = {
            Path.Combine(directory, "profiles.json.legacy-20200101-000000.bak"),
            Path.Combine(directory, "profiles.json.manual.bak"),
            Path.Combine(directory, "other.json.20190101-000000-" + Guid.NewGuid().ToString("N") + ".bak"),
            Path.Combine(directory, "profiles.json.20190101-000000-" + Guid.NewGuid().ToString("N") + ".bak.txt"),
            Path.Combine(directory, "xprofiles.json.20190101-000000-" + Guid.NewGuid().ToString("N") + ".bak")
        };
        foreach (string file in unrelated) File.WriteAllText(file, "keep");
        Func<string[]> owned = delegate {
            return Directory.GetFiles(directory).Where(f => System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(f),
                @"^profiles\.json\.\d{8}-\d{6}-[0-9a-f]{32}\.bak$")).ToArray();
        };

        // A locked old backup cannot be deleted; the save must still succeed and other pruning must continue.
        var changed = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"hdmi1\"}}}");
        using (new FileStream(fakes[0], FileMode.Open, FileAccess.Read, FileShare.None))
            WorkerConfiguration.Save(changed, path);
        Assert(File.ReadAllText(path).Contains("hdmi1"), "Pruning failure never fails the save");
        Assert(owned().Length == 21 && File.Exists(fakes[0]), "Locked backup survives while the newest 20 others are kept");
        for (int i = 1; i <= 5; i++) Assert(!File.Exists(fakes[i]), "Oldest owned backups are pruned");
        for (int i = 6; i < 25; i++) Assert(File.Exists(fakes[i]), "Newest owned backups are kept");

        WorkerConfiguration.Save(config, path);
        string[] remaining = owned();
        Assert(remaining.Length == 20, "Save keeps exactly the newest 20 owned backups");
        Assert(!File.Exists(fakes[0]) && !File.Exists(fakes[6]) && File.Exists(fakes[7]), "Pruning orders backups by name, newest first");
        Assert(remaining.Count(f => !fakes.Contains(f)) == 2, "Real backups from both saves are retained");
        foreach (string file in unrelated) Assert(File.Exists(file), "Pruning never touches unrelated backups: " + Path.GetFileName(file));
    }

    private static string Sha256Hex(string path)
    {
        using (var sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(File.ReadAllBytes(path))).Replace("-", "").ToLowerInvariant();
    }

    private static void TestExpectedConfigHashSaves(string root, WorkerService service)
    {
        string dir = Path.Combine(root, "hash-save");
        Directory.CreateDirectory(dir);
        string targetPath = Path.Combine(dir, "profiles.json");
        var v1 = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"0x05\"}}}");
        var v2 = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"hdmi1\"}}}");
        var v3 = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"dp1\"}}}");

        // Creating a missing file with expectedConfigHash="absent" succeeds.
        WorkerConfiguration.Save(v1, targetPath, "absent");
        Assert(File.Exists(targetPath) && File.ReadAllText(targetPath).Contains("0x05"), "Save with expectedConfigHash='absent' creates missing config");
        string h1 = Sha256Hex(targetPath);

        // Creating or overwriting an existing file with "absent" fails closed without touching file or creating backups.
        Exception absentConflict = null;
        try { WorkerConfiguration.Save(v2, targetPath, "absent"); } catch (Exception ex) { absentConflict = ex; }
        Assert(absentConflict is InvalidOperationException && absentConflict.Message.Contains("Profiles changed while the editor was open"),
            "Save with 'absent' against existing config must fail with concurrency conflict");
        Assert(Sha256Hex(targetPath) == h1 && Directory.GetFiles(dir, "*.bak").Length == 0, "Conflict leaves existing file and backups untouched");

        // Mismatched hash fails closed without touching file or creating backups.
        string wrongHash = new string('0', 64);
        if (wrongHash == h1) wrongHash = new string('1', 64);
        Exception hashConflict = null;
        try { WorkerConfiguration.Save(v2, targetPath, wrongHash); } catch (Exception ex) { hashConflict = ex; }
        Assert(hashConflict is InvalidOperationException && hashConflict.Message.Contains("Profiles changed while the editor was open"),
            "Save with mismatched hash must fail with concurrency conflict");
        Assert(Sha256Hex(targetPath) == h1 && Directory.GetFiles(dir, "*.bak").Length == 0, "Mismatched hash leaves file and backups untouched");

        // Missing file with 64-hex hash fails closed and does not create missing parent directory.
        string missingDir = Path.Combine(dir, "missing-subdir");
        string missingFile = Path.Combine(missingDir, "profiles.json");
        Throws(delegate { WorkerConfiguration.Save(v2, missingFile, h1); }, "Save with 64-hex hash on missing file must fail");
        Assert(!Directory.Exists(missingDir), "Failed save on missing path must not create parent directory");

        // Invalid expectedConfigHash strings throw InvalidDataException.
        foreach (string badHash in new[] { "", "bad", new string('a', 63), new string('a', 65), "absent\n", new string('g', 64) })
        {
            Exception invalidHashEx = null;
            try { WorkerConfiguration.Save(v2, targetPath, badHash); } catch (Exception ex) { invalidHashEx = ex; }
            Assert(invalidHashEx is InvalidDataException, "Invalid expectedConfigHash '" + badHash + "' must throw InvalidDataException");
        }
        Assert(Sha256Hex(targetPath) == h1 && Directory.GetFiles(dir, "*.bak").Length == 0, "Invalid hash leaves file untouched");

        // Matching uppercase hash succeeds.
        WorkerConfiguration.Save(v2, targetPath, h1.ToUpperInvariant());
        Assert(File.ReadAllText(targetPath).Contains("hdmi1"), "Save with matching uppercase hash succeeds");
        string h2 = Sha256Hex(targetPath);

        // WorkerService.Handle("saveConfig") forwarding: omitted, explicit null, "", "absent", match, mismatch.
        string pointerPath = Path.Combine(root, "config-path.txt");
        string savedPointer = File.ReadAllText(pointerPath);
        string serviceTarget = Path.Combine(dir, "service-profiles.json");
        File.WriteAllText(pointerPath, serviceTarget);
        try
        {
            var absentOk = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s1" }, { "action", "saveConfig" }, { "config", v1 }, { "expectedConfigHash", "absent" }
            })));
            Assert((bool)absentOk["success"], "WorkerService saveConfig with expectedConfigHash='absent' succeeds for new file");
            string sh1 = Sha256Hex(serviceTarget);

            var absentFail = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s2" }, { "action", "saveConfig" }, { "config", v2 }, { "expectedConfigHash", "absent" }
            })));
            Assert(!(bool)absentFail["success"] && Convert.ToString(absentFail["error"]).Contains("Profiles changed while the editor was open"),
                "WorkerService saveConfig with 'absent' fails when file exists");

            var emptyHashFail = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s3" }, { "action", "saveConfig" }, { "config", v2 }, { "expectedConfigHash", "" }
            })));
            Assert(!(bool)emptyHashFail["success"] && Sha256Hex(serviceTarget) == sh1,
                "WorkerService saveConfig with empty string expectedConfigHash must fail validation");

            var nullHashOk = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s4" }, { "action", "saveConfig" }, { "config", v2 }, { "expectedConfigHash", null }
            })));
            Assert((bool)nullHashOk["success"] && File.ReadAllText(serviceTarget).Contains("hdmi1"),
                "WorkerService saveConfig with explicit null expectedConfigHash preserves backward-compatible save");
            string sh2 = Sha256Hex(serviceTarget);

            var matchOk = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s5" }, { "action", "saveConfig" }, { "config", v3 }, { "expectedConfigHash", sh2 }
            })));
            Assert((bool)matchOk["success"] && File.ReadAllText(serviceTarget).Contains("dp1"),
                "WorkerService saveConfig with matching expectedConfigHash succeeds");

            var staleFail = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s6" }, { "action", "saveConfig" }, { "config", v1 }, { "expectedConfigHash", sh1 }
            })));
            Assert(!(bool)staleFail["success"] && Convert.ToString(staleFail["error"]).Contains("Profiles changed while the editor was open") &&
                File.ReadAllText(serviceTarget).Contains("dp1"),
                "WorkerService saveConfig with stale expectedConfigHash rejects overwrite");

            var omittedOk = Object(service.Handle(WorkerConfiguration.Json().Serialize(new Dictionary<string, object> {
                { "id", "s7" }, { "action", "saveConfig" }, { "config", v1 }
            })));
            Assert((bool)omittedOk["success"] && File.ReadAllText(serviceTarget).Contains("0x05"),
                "WorkerService saveConfig with omitted expectedConfigHash succeeds");
        }
        finally
        {
            File.WriteAllText(pointerPath, savedPointer);
        }
    }

    private static void TestThaiCultureAndLockedLogRotation(string root, string configPath)
    {
        string thaiLogs = Path.Combine(root, "logs-th");
        Directory.CreateDirectory(thaiLogs);
        string previousLogDir = Environment.GetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY");
        CultureInfo previousCulture = Thread.CurrentThread.CurrentCulture;
        CultureInfo previousUiCulture = Thread.CurrentThread.CurrentUICulture;
        try
        {
            Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", thaiLogs);
            CultureInfo thai = new CultureInfo("th-TH");
            Thread.CurrentThread.CurrentCulture = thai;
            Thread.CurrentThread.CurrentUICulture = thai;

            WorkerDiagnostics.Log(Object("{\"action\":\"profile\",\"profile\":\"work\"}"), configPath, DateTime.UtcNow, true,
                "{\"Success\":true,\"Results\":[{\"OperationId\":\"thai-op\",\"Status\":\"Accepted\"}]}", null);
            string[] created = Directory.GetFiles(thaiLogs, "operation-*.json");
            Assert(created.Length == 1, "Thai culture log creates one log file");
            string fileName = Path.GetFileName(created[0]);
            Assert(Regex.IsMatch(fileName, @"\Aoperation-20[0-9]{6}T[0-9]{13}-[0-9a-f]{32}\.json\z"),
                "Operation log filename must use Gregorian InvariantCulture timestamp under th-TH, got: " + fileName);
            string content = File.ReadAllText(created[0]);
            Assert(content.Contains("\"StartedAtUtc\":\"20") && content.Contains("\"CompletedAtUtc\":\"20"),
                "Operation log UTC timestamps must use Gregorian InvariantCulture under th-TH");
        }
        finally
        {
            Thread.CurrentThread.CurrentCulture = previousCulture;
            Thread.CurrentThread.CurrentUICulture = previousUiCulture;
            Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", previousLogDir);
        }

        string lockedLogs = Path.Combine(root, "logs-locked");
        Directory.CreateDirectory(lockedLogs);
        try
        {
            Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", lockedLogs);
            var seeded = new List<string>();
            for (int i = 0; i < 101; i++)
            {
                string stamp = "20200101T000" + i.ToString("000", CultureInfo.InvariantCulture) + "0000000";
                string file = Path.Combine(lockedLogs, "operation-" + stamp + "-" + Guid.NewGuid().ToString("N") + ".json");
                File.WriteAllText(file, "{}");
                seeded.Add(file);
            }
            // seeded[1] is older than the newest 100 files (index 100 when sorted descending after adding 1 new log),
            // and seeded[0] is even older (index 101). Locking seeded[1] must not prevent deleting seeded[0].
            using (new FileStream(seeded[1], FileMode.Open, FileAccess.Read, FileShare.None))
            {
                WorkerDiagnostics.Log(Object("{\"action\":\"profile\",\"profile\":\"work\"}"), configPath, DateTime.UtcNow, true,
                    "{\"Success\":true,\"Results\":[{\"OperationId\":\"locked-rot\",\"Status\":\"Accepted\"}]}", null);
            }
            Assert(File.Exists(seeded[1]), "Locked old operation log survives rotation");
            Assert(!File.Exists(seeded[0]), "Unlocked older operation log must still be deleted after a locked file");
            Assert(Directory.GetFiles(lockedLogs, "operation-*.json").Length == 101,
                "Rotation retains the newest 100 logs plus the single locked older log");
        }
        finally
        {
            Environment.SetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY", previousLogDir);
        }
    }

    private static void TestProcess(string root, string worker)
    {
        string app = Path.Combine(root, "app"); Directory.CreateDirectory(app);
        string copied = Path.Combine(app, "MonitorTools.Worker.exe"); File.Copy(worker, copied);
        RunWorkerProcess(root, copied, false);
        RunWorkerProcess(root, copied, true);
    }

    private static void RunWorkerProcess(string root, string copied, bool byteOrderMark)
    {
        string pointerPath = Path.Combine(root, "config-path.txt");
        string savedPointer = File.Exists(pointerPath) ? File.ReadAllText(pointerPath) : null;
        string stdioConfigPath = Path.Combine(root, "stdio-save-" + (byteOrderMark ? "65001" : "437") + ".json");
        File.WriteAllText(pointerPath, stdioConfigPath);
        try
        {
            using (var parent = Process.GetCurrentProcess())
            using (var process = new Process())
            {
                process.StartInfo = new ProcessStartInfo(copied, "--parent " + parent.Id + " --parent-start " + parent.StartTime.ToUniversalTime().Ticks) {
                    UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                    StandardOutputEncoding = new UTF8Encoding(false), StandardErrorEncoding = new UTF8Encoding(false)
                };
                try
                {
                    process.Start();
                    var errors = process.StandardError.ReadToEndAsync();
                    if (byteOrderMark)
                    {
                        // A parent with a UTF-8 console input encoding emits this preamble before any request.
                        process.StandardInput.BaseStream.Write(new byte[] { 0xEF, 0xBB, 0xBF }, 0, 3);
                        process.StandardInput.BaseStream.Flush();
                    }

                    Func<Dictionary<string, object>, Dictionary<string, object>> send = delegate(Dictionary<string, object> req)
                    {
                        process.StandardInput.WriteLine(WorkerConfiguration.Json().Serialize(req));
                        process.StandardInput.Flush();
                        var read = process.StandardOutput.ReadLineAsync();
                        Assert(read.Wait(5000), "Worker responds within bound");
                        return Object(read.Result);
                    };

                    // First request (immediately after BOM when byteOrderMark == true): saveConfig with expectedConfigHash="absent".
                    var cfg1 = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"0x05\"}}}");
                    var saveAbsent = send(new Dictionary<string, object> {
                        { "id", "save-absent" }, { "action", "saveConfig" }, { "config", cfg1 }, { "expectedConfigHash", "absent" }
                    });
                    Assert((bool)saveAbsent["success"] && (string)saveAbsent["id"] == "save-absent" && File.Exists(stdioConfigPath),
                        "Stdio saveConfig with 'absent' succeeds" + (byteOrderMark ? " after UTF-8 BOM" : ""));
                    string hash1 = Sha256Hex(stdioConfigPath);

                    // Matching hash succeeds.
                    var cfg2 = Object("{\"schemaVersion\":2,\"profiles\":{\"work\":{\"left\":\"hdmi1\"}}}");
                    var saveMatch = send(new Dictionary<string, object> {
                        { "id", "save-match" }, { "action", "saveConfig" }, { "config", cfg2 }, { "expectedConfigHash", hash1 }
                    });
                    Assert((bool)saveMatch["success"] && File.ReadAllText(stdioConfigPath).Contains("hdmi1"),
                        "Stdio saveConfig with matching hash succeeds");
                    string hash2 = Sha256Hex(stdioConfigPath);

                    // Mismatched hash fails closed without overwriting.
                    var saveMismatch = send(new Dictionary<string, object> {
                        { "id", "save-mismatch" }, { "action", "saveConfig" }, { "config", cfg1 }, { "expectedConfigHash", hash1 }
                    });
                    Assert(!(bool)saveMismatch["success"] &&
                        Convert.ToString(saveMismatch["error"]).Contains("Profiles changed while the editor was open") &&
                        Sha256Hex(stdioConfigPath) == hash2,
                        "Stdio saveConfig with mismatched hash fails closed");

                    // Explicit null hash overwrites without conflict check.
                    var saveNull = send(new Dictionary<string, object> {
                        { "id", "save-null" }, { "action", "saveConfig" }, { "config", cfg1 }, { "expectedConfigHash", null }
                    });
                    Assert((bool)saveNull["success"] && File.ReadAllText(stdioConfigPath).Contains("0x05"),
                        "Stdio saveConfig with null expectedConfigHash succeeds");

                    int initialId = 0;
                    for (int i = 0; i < 3; i++)
                    {
                        var response = send(new Dictionary<string, object> { { "id", i.ToString() }, { "action", "ping" } });
                        Assert((bool)response["success"] && (string)response["id"] == i.ToString(), "Real stdio correlation" + (byteOrderMark ? " after a UTF-8 BOM" : ""));
                        int pid = Convert.ToInt32(Object((string)response["payload"])["processId"]);
                        if (i == 0) initialId = pid;
                        Assert(initialId == pid, "Worker persists across requests");
                    }
                    process.StandardInput.Close();
                    Assert(process.WaitForExit(5000), "Worker exits on parent pipe EOF");
                    Assert(process.ExitCode == 0, "Worker clean exit: " + errors.Result);
                }
                finally { try { if (!process.HasExited) { process.Kill(); process.WaitForExit(5000); } } catch (InvalidOperationException) { } }
            }
        }
        finally
        {
            if (savedPointer != null) File.WriteAllText(pointerPath, savedPointer);
        }
    }
}
