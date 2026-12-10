using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

internal static class TrayProgram
{
    private static TrayApplication current;
    private static readonly FaultThrottle faultThrottle = new FaultThrottle(TimeSpan.FromSeconds(60));

    [STAThread]
    private static int Main()
    {
        bool created;
        using (Mutex singleInstance = new Mutex(true, "Local\\MonitorTools.Tray", out created))
        {
            if (!created) return 0;
            try
            {
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
                Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e) { ReportFault("UI thread exception", e.Exception); };
                AppDomain.CurrentDomain.UnhandledException += delegate(object sender, UnhandledExceptionEventArgs e) {
                    TrayLog.Write(e.IsTerminating ? "Unhandled exception (terminating)" : "Unhandled exception", e.ExceptionObject);
                };
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                using (TrayApplication tray = new TrayApplication())
                {
                    current = tray;
                    Application.Run(tray);
                    current = null;
                }
            }
            catch (Exception error)
            {
                TrayLog.Write("Startup failure", error);
                try
                {
                    MessageBox.Show("Monitor Tools could not start. Details were written to:\r\n" + TrayLog.LogPath(), "Monitor Tools", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
                catch (Exception) { }
                return 1;
            }
        }
        return 0;
    }

    // Runs every step even when earlier ones throw, so cleanup after a failure can never replace the failure being reported.
    internal static void RunAll(params Action[] steps)
    {
        foreach (Action step in steps)
        {
            try { step(); }
            catch (Exception) { }
        }
    }

    // Logs every UI-thread fault but shows a balloon at most once a minute, so a repeating fault cannot flood the desktop.
    private static void ReportFault(string source, Exception error)
    {
        try
        {
            TrayLog.Write(source, error);
            if (!faultThrottle.TryAcquire(DateTime.UtcNow)) return;
            string text = "An unexpected error was logged to " + TrayLog.LogPath() + ". Monitor Tools is still running.";
            TrayApplication tray = current;
            if (tray != null) tray.ShowFault(text);
            else MessageBox.Show(text, "Monitor Tools", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        catch (Exception) { }
    }
}

internal sealed class FaultThrottle
{
    private readonly TimeSpan interval;
    private DateTime last = DateTime.MinValue;
    private bool used;

    internal FaultThrottle(TimeSpan minimumInterval) { interval = minimumInterval; }

    // True when a notice may be shown at the given time; records it so the next one waits for the interval.
    internal bool TryAcquire(DateTime now)
    {
        if (used && now >= last && now - last < interval) return false;
        used = true; last = now;
        return true;
    }
}

internal static class TrayLog
{
    internal const string FileName = "tray-error.log";
    internal const int MaxBytes = 256 * 1024;
    private const int MaxEntryCharacters = 32000;
    private static readonly object gate = new object();

    // Same rule as Get-MonitorToolsLogDirectory in MonitorTools.Common.ps1.
    internal static string LogDirectory()
    {
        string configured = Environment.GetEnvironmentVariable("MONITOR_TOOLS_LOG_DIRECTORY");
        if (!String.IsNullOrWhiteSpace(configured)) return configured;
        return System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Monitor Tools\\logs");
    }

    internal static string LogPath() { return System.IO.Path.Combine(LogDirectory(), FileName); }

    // Appends a timestamped entry, trimming the oldest content to stay under MaxBytes. Never throws; returns whether it wrote.
    internal static bool Write(string source, object fault)
    {
        try
        {
            string text = fault == null ? "(no exception object)" : fault.ToString();
            if (text.Length > MaxEntryCharacters) text = text.Substring(0, MaxEntryCharacters) + " [entry truncated]";
            string entry = "[" + DateTimeOffset.Now.ToString("yyyy-MM-ddTHH:mm:ss.fffzzz") + "] " + source + "\r\n" + text + "\r\n\r\n";
            byte[] added = new UTF8Encoding(false).GetBytes(entry);
            lock (gate)
            {
                string path = LogPath();
                System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(path));
                long length = File.Exists(path) ? new FileInfo(path).Length : 0;
                if (length + added.Length <= MaxBytes)
                {
                    using (FileStream stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read)) stream.Write(added, 0, added.Length);
                    return true;
                }
                // Keep the newest half of the budget from the old content, starting at a line boundary.
                int keep = (int)Math.Min(length, MaxBytes / 2);
                byte[] tail = new byte[keep];
                using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    stream.Seek(length - keep, SeekOrigin.Begin);
                    int read = 0;
                    while (read < keep) { int count = stream.Read(tail, read, keep - read); if (count <= 0) break; read += count; }
                    keep = read;
                }
                int start = 0;
                if (keep == MaxBytes / 2) { start = Array.IndexOf(tail, (byte)'\n'); start = start < 0 ? keep : start + 1; }
                byte[] marker = new UTF8Encoding(false).GetBytes("[older entries removed to keep this log small]\r\n");
                using (FileStream stream = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read))
                {
                    stream.Write(marker, 0, marker.Length);
                    stream.Write(tail, start, keep - start);
                    stream.Write(added, 0, added.Length);
                }
            }
            return true;
        }
        catch (Exception) { return false; }
    }
}

internal sealed class TrayApplication : ApplicationContext
{
    private readonly string root;
    private readonly JavaScriptSerializer json = new JavaScriptSerializer();
    private readonly NotifyIcon icon = new NotifyIcon();
    private readonly HotkeyWindow hotkeys = new HotkeyWindow();
    private readonly Control dispatcher = new Control();
    private readonly System.Windows.Forms.Timer rescanTimer = new System.Windows.Forms.Timer();
    private readonly WorkerClient worker;
    private Dictionary<string, object> config = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
    private List<Dictionary<string, object>> inventory = new List<Dictionary<string, object>>();
    private string configPath;
    private string configHash;
    private string recent = "No operations yet.";
    private bool commandRunning;
    private string pendingProfile;
    private string pendingMonitorId;
    private string pendingSaveProfile;
    private string pendingSaveMonitorId;
    private bool scanRunning;
    private bool scanPending;
    private bool scanNotifyPending;
    private bool exiting;
    private bool settingsRunning;
    private bool diagnosticsRunning;
    private ProfileEditor openEditor;
    private ContextMenuStrip deferredMenu;
    private readonly List<ContextMenuStrip> retiringMenus = new List<ContextMenuStrip>();
    internal Action<string, string, MessageBoxIcon> AlertHandler { get; set; }

    internal TrayApplication() : this(
        Directory.GetParent(AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar)).FullName,
        new ProcessWorkerConnectionFactory()) { }

    internal TrayApplication(string applicationRoot, IWorkerConnectionFactory connectionFactory)
    {
        if (String.IsNullOrWhiteSpace(applicationRoot)) throw new ArgumentNullException("applicationRoot");
        if (connectionFactory == null) throw new ArgumentNullException("connectionFactory");
        root = Path.GetFullPath(applicationRoot);
        try
        {
            dispatcher.CreateControl();
            worker = new WorkerClient(root, connectionFactory);
            // Runs on a pool thread; TrayLog is thread-safe and never throws.
            worker.IdleExitObserved = delegate(string detail) {
                TrayLog.Write("Worker exited while idle and was replaced", String.IsNullOrWhiteSpace(detail) ? "(no error output)" : detail);
            };
            configPath = ResolveConfigPath();
            icon.Icon = SystemIcons.Application;
            icon.Text = "Monitor Tools";
            icon.Visible = true;
            icon.DoubleClick += delegate { ShowEditor(); };
            hotkeys.Pressed += delegate(string profile) { RunProfile(profile, null); };
            hotkeys.RegistrationFailed += HotkeyRegistrationFailed;
            rescanTimer.Interval = 1500;
            rescanTimer.Tick += delegate { rescanTimer.Stop(); RefreshInventory(false); };
            SystemEvents.DisplaySettingsChanged += DisplayChanged;
            SystemEvents.PowerModeChanged += PowerChanged;
            LoadConfig();
            BuildMenu();
            RefreshInventory(false);
        }
        catch (Exception)
        {
            // Leave no ghost tray icon, hotkeys, or system event hooks behind a failed startup.
            // Each step is isolated so a failing cleanup cannot replace the startup exception that Main reports.
            TrayProgram.RunAll(
                delegate { SystemEvents.DisplaySettingsChanged -= DisplayChanged; },
                delegate { SystemEvents.PowerModeChanged -= PowerChanged; },
                delegate { rescanTimer.Dispose(); },
                delegate { icon.Visible = false; },
                delegate { if (icon.ContextMenuStrip != null) { icon.ContextMenuStrip.Closed -= ApplyDeferredMenu; icon.ContextMenuStrip.Dispose(); icon.ContextMenuStrip = null; } },
                delegate { if (deferredMenu != null) { deferredMenu.Dispose(); deferredMenu = null; } },
                delegate { icon.Dispose(); },
                delegate { hotkeys.Dispose(); },
                delegate { if (worker != null) worker.Dispose(); },
                delegate { dispatcher.Dispose(); });
            throw;
        }
    }

    internal void ShowFault(string text)
    {
        if (exiting || dispatcher.IsDisposed) return;
        icon.ShowBalloonTip(8000, "Monitor Tools", Truncate(text, 240), ToolTipIcon.Error);
    }

    private string ResolveConfigPath()
    {
        string pointer = Path.Combine(root, "config-path.txt");
        if (File.Exists(pointer))
        {
            string value = File.ReadAllText(pointer).Trim();
            if (String.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value))
                throw new InvalidDataException("The installed configuration path must be absolute. Run Repair.");
            return Path.GetFullPath(value);
        }
        return Path.Combine(root, "monitor-profiles.json");
    }

    private void LoadConfig()
    {
        configHash = null;
        try
        {
            string computedHash;
            Dictionary<string, object> loaded;
            try
            {
                byte[] bytes = File.ReadAllBytes(configPath);
                using (SHA256 algorithm = SHA256.Create())
                {
                    computedHash = BitConverter.ToString(algorithm.ComputeHash(bytes)).Replace("-", "").ToLowerInvariant();
                }
                string text;
                using (StreamReader reader = new StreamReader(new MemoryStream(bytes), Encoding.UTF8, true))
                {
                    text = reader.ReadToEnd();
                }
                loaded = NormalizeDictionary(json.Deserialize<Dictionary<string, object>>(text));
            }
            catch (FileNotFoundException)
            {
                computedHash = "absent";
                loaded = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
            }
            catch (DirectoryNotFoundException)
            {
                computedHash = "absent";
                loaded = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
            }
            config = loaded ?? new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
            configHash = computedHash;
            RegisterHotkeys();
        }
        catch (Exception error)
        {
            recent = "Configuration error: " + error.Message;
            icon.ShowBalloonTip(5000, "Monitor Tools", recent, ToolTipIcon.Error);
        }
    }

    internal static Dictionary<string, object> NormalizeDictionary(Dictionary<string, object> source)
    {
        if (source == null) return null;
        Dictionary<string, object> result = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
        foreach (KeyValuePair<string, object> pair in source)
            result[pair.Key] = NormalizeJsonValue(pair.Value);
        return result;
    }

    private static object NormalizeJsonValue(object value)
    {
        IDictionary<string, object> map = value as IDictionary<string, object>;
        if (map != null)
        {
            Dictionary<string, object> copy = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
            foreach (KeyValuePair<string, object> pair in map)
                copy[pair.Key] = NormalizeJsonValue(pair.Value);
            return copy;
        }
        IList list = value as IList;
        if (list != null)
        {
            object[] items = new object[list.Count];
            for (int i = 0; i < list.Count; i++)
                items[i] = NormalizeJsonValue(list[i]);
            return items;
        }
        return value;
    }

    private static Dictionary<string, object> ObjectMap(object value)
    {
        return value as Dictionary<string, object>;
    }

    private Dictionary<string, object> Profiles()
    {
        Dictionary<string, object> profiles;
        object value;
        return config.TryGetValue("profiles", out value) && (profiles = ObjectMap(value)) != null
            ? profiles : new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
    }

    private Dictionary<string, object> ConfiguredMonitors()
    {
        Dictionary<string, object> monitors;
        object value;
        return config.TryGetValue("monitors", out value) && (monitors = ObjectMap(value)) != null
            ? monitors : new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
    }

    private Dictionary<string, string> HotkeyMap()
    {
        Dictionary<string, object> values = null;
        object direct;
        bool hasTopLevel = config.TryGetValue("hotkeys", out direct);
        if (hasTopLevel) values = ObjectMap(direct);
        else
        {
            object settingsValue;
            Dictionary<string, object> settings;
            if (config.TryGetValue("settings", out settingsValue) && (settings = ObjectMap(settingsValue)) != null)
            {
                object nested;
                if (settings.TryGetValue("hotkeys", out nested)) values = ObjectMap(nested);
            }
        }
        Dictionary<string, string> result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (values != null) foreach (KeyValuePair<string, object> pair in values) result[pair.Key] = Convert.ToString(pair.Value);
        return result;
    }

    private void RegisterHotkeys()
    {
        hotkeys.Replace(HotkeyMap());
    }

    private void HotkeyRegistrationFailed(List<HotkeyFailure> failures)
    {
        List<string> details = new List<string>();
        foreach (HotkeyFailure failure in failures)
        {
            if (failure.Invalid) details.Add(failure.Hotkey + " (invalid)");
            else
            {
                string attempts = failure.Attempts == 1 ? "1 attempt" : failure.Attempts + " attempts";
                details.Add(failure.Hotkey + " (Win32 " + failure.NativeError + ": " +
                    new Win32Exception(failure.NativeError).Message + "; " + attempts + ")");
            }
        }
        recent = "Hotkey unavailable: " + String.Join(", ", details.ToArray()) +
            ". Close the app holding the key and restart Monitor Tools, or edit the hotkey from the tray menu.";
        string keys = Truncate(String.Join(", ", failures.Select(failure => failure.Hotkey +
            (failure.Invalid ? " (invalid)" : " (error " + failure.NativeError + ")")).ToArray()), 90);
        string guidance = "Hotkeys unavailable: " + keys +
            ". Close the app using them, or open Profiles and hotkeys and save to retry.";
        icon.ShowBalloonTip(8000, "Monitor Tools hotkey conflict", guidance, ToolTipIcon.Warning);
        BuildMenu();
    }

    private string MonitorLabel(string stableId)
    {
        Dictionary<string, object> monitors = ConfiguredMonitors();
        object itemValue;
        Dictionary<string, object> item;
        object label;
        if (monitors.TryGetValue(stableId, out itemValue) && (item = ObjectMap(itemValue)) != null && item.TryGetValue("label", out label) && !String.IsNullOrWhiteSpace(Convert.ToString(label)))
            return Convert.ToString(label);
        Dictionary<string, object> live = inventory.FirstOrDefault(delegate(Dictionary<string, object> candidate) {
            object id; return candidate.TryGetValue("StableId", out id) && String.Equals(Convert.ToString(id), stableId, StringComparison.OrdinalIgnoreCase);
        });
        if (live != null)
        {
            object position; object model;
            live.TryGetValue("Position", out position); live.TryGetValue("Model", out model);
            return Convert.ToString(position) + (model == null ? "" : " — " + Convert.ToString(model));
        }
        return stableId;
    }

    private void BuildMenu()
    {
        ContextMenuStrip menu = new ContextMenuStrip();
        ToolStripMenuItem heading = new ToolStripMenuItem("Monitor Tools") { Enabled = false };
        menu.Items.Add(heading);
        foreach (KeyValuePair<string, object> profile in Profiles().OrderBy(delegate(KeyValuePair<string, object> pair) { return pair.Key; }))
        {
            string name = profile.Key;
            ToolStripMenuItem item = new ToolStripMenuItem(ProfileDisplayName(name));
            item.Click += delegate { RunProfile(name, null); };
            item.Enabled = !settingsRunning;
            menu.Items.Add(item);
        }
        menu.Items.Add(new ToolStripSeparator());
        ToolStripMenuItem monitorsMenu = new ToolStripMenuItem("One monitor");
        Dictionary<string, object> monitors = ConfiguredMonitors();
        foreach (string stableId in monitors.Keys.OrderBy(delegate(string id) { return MonitorLabel(id); }))
        {
            ToolStripMenuItem monitorMenu = new ToolStripMenuItem(MonitorLabel(stableId));
            foreach (KeyValuePair<string, object> profile in Profiles())
            {
                Dictionary<string, object> assignments = ObjectMap(profile.Value);
                if (assignments == null || !assignments.ContainsKey(stableId)) continue;
                string capturedProfile = profile.Key;
                string capturedId = stableId;
                ToolStripMenuItem profileItem = new ToolStripMenuItem(ProfileDisplayName(capturedProfile));
                profileItem.Click += delegate { RunProfile(capturedProfile, capturedId); };
                profileItem.Enabled = !settingsRunning;
                monitorMenu.DropDownItems.Add(profileItem);
            }
            monitorsMenu.DropDownItems.Add(monitorMenu);
        }
        monitorsMenu.Enabled = monitorsMenu.DropDownItems.Count > 0 && !settingsRunning;
        menu.Items.Add(monitorsMenu);
        menu.Items.Add(new ToolStripSeparator());
        ToolStripMenuItem recentItem = new ToolStripMenuItem("Recent: " + Truncate(recent, 90)) { Enabled = false };
        menu.Items.Add(recentItem);
        ToolStripMenuItem refresh = new ToolStripMenuItem("Rescan displays");
        refresh.Click += delegate { RefreshInventory(true); };
        refresh.Enabled = true;
        menu.Items.Add(refresh);
        ToolStripMenuItem editor = new ToolStripMenuItem("Edit profiles and hotkeys...");
        editor.Click += delegate { ShowEditor(); };
        editor.Enabled = !commandRunning && !settingsRunning;
        menu.Items.Add(editor);
        ToolStripMenuItem diagnostics = new ToolStripMenuItem("Export diagnostics...");
        diagnostics.Click += delegate { ExportDiagnostics(); };
        diagnostics.Enabled = !diagnosticsRunning;
        menu.Items.Add(diagnostics);
        menu.Items.Add(new ToolStripSeparator());
        ToolStripMenuItem exit = new ToolStripMenuItem("Exit");
        exit.Click += delegate { ExitThread(); };
        menu.Items.Add(exit);
        ContextMenuStrip current = icon.ContextMenuStrip;
        if (current != null && current.Visible)
        {
            ContextMenuStrip staleDeferred = deferredMenu;
            deferredMenu = menu;
            if (staleDeferred != null) staleDeferred.Dispose();
            current.Closed -= ApplyDeferredMenu;
            current.Closed += ApplyDeferredMenu;
            return;
        }
        if (deferredMenu != null)
        {
            deferredMenu.Dispose();
            deferredMenu = null;
        }
        if (current != null) current.Closed -= ApplyDeferredMenu;
        icon.ContextMenuStrip = menu;
        if (current != null) current.Dispose();
    }

    private void ApplyDeferredMenu(object sender, ToolStripDropDownClosedEventArgs e)
    {
        ContextMenuStrip closed = sender as ContextMenuStrip;
        if (closed != null) closed.Closed -= ApplyDeferredMenu;
        ContextMenuStrip next = deferredMenu;
        deferredMenu = null;
        if (next == null) return;
        if (exiting)
        {
            next.Dispose();
            return;
        }
        ContextMenuStrip previous = icon.ContextMenuStrip;
        icon.ContextMenuStrip = next;
        if (previous != null && !Object.ReferenceEquals(previous, next))
        {
            if (!exiting && !dispatcher.IsDisposed && dispatcher.IsHandleCreated)
            {
                retiringMenus.Add(previous);
                try
                {
                    dispatcher.BeginInvoke(new Action(delegate {
                        retiringMenus.Remove(previous);
                        if (!previous.IsDisposed) previous.Dispose();
                    }));
                }
                catch (ObjectDisposedException)
                {
                    retiringMenus.Remove(previous);
                    if (!previous.IsDisposed) previous.Dispose();
                }
                catch (InvalidOperationException)
                {
                    retiringMenus.Remove(previous);
                    if (!previous.IsDisposed) previous.Dispose();
                }
            }
            else
            {
                previous.Dispose();
            }
        }
    }

    private string ProfileDisplayName(string profile)
    {
        object computersValue;
        Dictionary<string, object> computers;
        object friendly;
        if (config.TryGetValue("computers", out computersValue) && (computers = ObjectMap(computersValue)) != null &&
            computers.TryGetValue(profile, out friendly) && !String.IsNullOrWhiteSpace(Convert.ToString(friendly))) return Convert.ToString(friendly);
        return profile;
    }

    private static string Truncate(string value, int length)
    {
        value = (value ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        return value.Length <= length ? value : value.Substring(0, length - 1) + "…";
    }

    internal static string FormatProfileCompletion(string displayName, string output)
    {
        if (!String.IsNullOrWhiteSpace(output))
        {
            try
            {
                JavaScriptSerializer serializer = new JavaScriptSerializer { MaxJsonLength = 4 * 1024 * 1024 };
                Dictionary<string, object> parsed = NormalizeDictionary(serializer.Deserialize<Dictionary<string, object>>(output));
                object resultsValue;
                IList results;
                if (parsed != null && parsed.TryGetValue("Results", out resultsValue) && (results = resultsValue as IList) != null)
                {
                    int total = results.Count;
                    int accepted = 0;
                    foreach (object entry in results)
                    {
                        IDictionary<string, object> item = entry as IDictionary<string, object>;
                        if (item == null) continue;
                        object acceptedValue;
                        if (item.TryGetValue("ApiAccepted", out acceptedValue) && acceptedValue != null)
                        {
                            if (Convert.ToBoolean(acceptedValue, CultureInfo.InvariantCulture)) accepted++;
                        }
                        else
                        {
                            object statusValue;
                            if (item.TryGetValue("Status", out statusValue) &&
                                String.Equals(Convert.ToString(statusValue, CultureInfo.InvariantCulture), "Accepted", StringComparison.OrdinalIgnoreCase))
                                accepted++;
                        }
                    }
                    return "Completed " + displayName + ": " +
                        accepted.ToString(CultureInfo.InvariantCulture) + "/" +
                        total.ToString(CultureInfo.InvariantCulture) + " accepted.";
                }
            }
            catch (Exception) { }
        }
        return "Completed " + displayName + ": " + Truncate(output, 180);
    }

    private async void RunProfile(string profile, string monitorId)
    {
        if (exiting) return;
        if (settingsRunning)
        {
            pendingSaveProfile = profile; pendingSaveMonitorId = monitorId;
            recent = "Queued " + ProfileDisplayName(profile) + "; it will run after profiles are saved.";
            BuildMenu(); return;
        }
        if (commandRunning)
        {
            pendingProfile = profile; pendingMonitorId = monitorId;
            recent = "Queued " + ProfileDisplayName(profile) + "; it will run after the active operation.";
            BuildMenu(); return;
        }
        // Everything after the flag is set sits inside the try, so no exit path can leave commandRunning stuck on.
        commandRunning = true;
        bool refreshAfter = false;
        try
        {
            recent = "Switching " + ProfileDisplayName(profile) + (monitorId == null ? "" : " on " + MonitorLabel(monitorId)) + "...";
            BuildMenu();
            Dictionary<string, object> request = new Dictionary<string, object>();
            request["action"] = "profile";
            request["profile"] = profile;
            if (monitorId != null) request["monitorId"] = monitorId;
            string output = await worker.InvokeAsync(request, 120000);
            if (exiting) return;
            refreshAfter = true;
            recent = FormatProfileCompletion(ProfileDisplayName(profile), output);
            icon.ShowBalloonTip(3500, "Monitor Tools", "Profile completed. Open the tray menu for details.", ToolTipIcon.Info);
        }
        catch (Exception error)
        {
            if (exiting) return;
            WorkerRequestException workerError = error as WorkerRequestException;
            refreshAfter = workerError != null;
            pendingProfile = null; pendingMonitorId = null;
            recent = "Failed: " + error.Message + (workerError != null && !String.IsNullOrWhiteSpace(workerError.Payload)
                ? " Results: " + Truncate(workerError.Payload, 180) : "");
            icon.ShowBalloonTip(6000, "Monitor Tools", Truncate(recent, 240), ToolTipIcon.Error);
        }
        finally
        {
            commandRunning = false;
            if (!exiting)
            {
                // Take the queued request before touching the menu, so a menu failure cannot strand or replay it.
                string nextProfile = pendingProfile, nextMonitor = pendingMonitorId;
                pendingProfile = null; pendingMonitorId = null;
                try { BuildMenu(); }
                finally
                {
                    if (nextProfile != null) RunProfile(nextProfile, nextMonitor);
                    if (refreshAfter) QueueInventoryRefresh(false);
                }
            }
        }
    }

    private async void RefreshInventory(bool notify)
    {
        if (exiting) return;
        if (scanRunning)
        {
            scanPending = true;
            scanNotifyPending = scanNotifyPending || notify;
            return;
        }
        scanRunning = true;
        try
        {
            Dictionary<string, object> request = new Dictionary<string, object>();
            request["action"] = "list";
            string output = await worker.InvokeAsync(request, 60000);
            if (exiting) return;
            inventory = DeserializeRows(output);
            if (notify)
            {
                recent = "Found " + inventory.Count + " DDC/CI monitor" + (inventory.Count == 1 ? "." : "s.");
                icon.ShowBalloonTip(2500, "Monitor Tools", recent, ToolTipIcon.Info);
            }
            BuildMenu();
        }
        catch (Exception error)
        {
            if (exiting) return;
            recent = "Rescan failed: " + error.Message;
            BuildMenu();
            if (notify) icon.ShowBalloonTip(5000, "Monitor Tools", Truncate(recent, 240), ToolTipIcon.Warning);
        }
        finally
        {
            scanRunning = false;
            if (!exiting && scanPending)
            {
                bool notifyNext = scanNotifyPending;
                scanPending = false; scanNotifyPending = false;
                RefreshInventory(notifyNext);
            }
        }
    }

    private void QueueInventoryRefresh(bool notify)
    {
        if (exiting) return;
        if (scanRunning)
        {
            scanPending = true;
            scanNotifyPending = scanNotifyPending || notify;
        }
        else RefreshInventory(notify);
    }

    private List<Dictionary<string, object>> DeserializeRows(string output)
    {
        string value = output.Trim();
        List<Dictionary<string, object>> rows;
        if (value.StartsWith("[")) rows = json.Deserialize<List<Dictionary<string, object>>>(value) ?? new List<Dictionary<string, object>>();
        else
        {
            Dictionary<string, object> one = json.Deserialize<Dictionary<string, object>>(value);
            rows = one == null ? new List<Dictionary<string, object>>() : new List<Dictionary<string, object>> { one };
        }
        for (int i = 0; i < rows.Count; i++) rows[i] = NormalizeDictionary(rows[i]);
        return rows;
    }

    private List<string> LiveMonitorIds()
    {
        List<string> ids = new List<string>();
        foreach (Dictionary<string, object> item in inventory)
        {
            object id;
            if (item != null && item.TryGetValue("StableId", out id))
            {
                string text = Convert.ToString(id);
                if (!String.IsNullOrWhiteSpace(text)) ids.Add(text);
            }
        }
        return ids;
    }

    private void ShowAlert(string text, string caption, MessageBoxIcon iconType)
    {
        if (AlertHandler != null) AlertHandler(text, caption, iconType);
        else MessageBox.Show(text, caption, MessageBoxButtons.OK, iconType);
    }

    private async void ShowEditor()
    {
        if (exiting || settingsRunning || commandRunning) return;
        // The tray icon stays clickable while the modal editor is up; a second request surfaces the open editor instead of
        // starting another one from the same configuration snapshot.
        if (openEditor != null)
        {
            if (!openEditor.IsDisposed)
            {
                if (openEditor.WindowState == FormWindowState.Minimized) openEditor.WindowState = FormWindowState.Normal;
                openEditor.Activate();
                openEditor.BringToFront();
            }
            return;
        }
        ProfileEditor editor = null;
        string openedHash = configHash;
        try
        {
            DialogResult choice;
            try
            {
                editor = new ProfileEditor(config, MonitorLabel, HotkeyMap(), LiveMonitorIds());
                openEditor = editor;
                choice = editor.ShowDialog();
            }
            catch (Exception error)
            {
                // A malformed configuration must give the same visible answer on every attempt.
                TrayLog.Write("Profile editor failed to open", error);
                ShowAlert("The profile editor could not open: " + error.Message + "\r\nDetails were written to:\r\n" + TrayLog.LogPath(), "Monitor Tools", MessageBoxIcon.Error);
                return;
            }
            finally { openEditor = null; }
            if (choice != DialogResult.OK) return;
            await SaveEditorResultAsync(editor.Result, openedHash);
        }
        finally { if (editor != null) editor.Dispose(); }
    }

    internal async Task SaveEditorResultAsync(Dictionary<string, object> updatedConfig, string expectedHash)
    {
        if (exiting || settingsRunning || commandRunning) return;
        // The flag is set immediately before the try whose finally clears it; nothing that can throw sits between.
        settingsRunning = true;
        bool saved = false;
        try
        {
            BuildMenu();
            Dictionary<string, object> request = new Dictionary<string, object>();
            request["action"] = "saveConfig";
            request["config"] = updatedConfig;
            if (expectedHash != null) request["expectedConfigHash"] = expectedHash;
            await worker.InvokeAsync(request, 30000);
            if (exiting) return;
            saved = true;
            recent = "Profiles and hotkeys saved.";
            LoadConfig();
            BuildMenu();
        }
        catch (Exception error) { if (!exiting) ShowAlert(error.Message, "Monitor Tools", MessageBoxIcon.Error); }
        finally
        {
            settingsRunning = false;
            if (!exiting)
            {
                // A request queued during the save runs only if the save succeeded; either way it is taken before the menu is rebuilt.
                string nextProfile = saved ? pendingSaveProfile : null, nextMonitor = saved ? pendingSaveMonitorId : null;
                pendingSaveProfile = null; pendingSaveMonitorId = null;
                try { BuildMenu(); }
                finally { if (nextProfile != null) RunProfile(nextProfile, nextMonitor); }
            }
        }
    }

    private async void ExportDiagnostics()
    {
        if (exiting || diagnosticsRunning) return;
        // Set before any dialog is shown: the tray icon stays clickable while the file dialog and prompts are open.
        diagnosticsRunning = true;
        try
        {
            BuildMenu();
            using (SaveFileDialog dialog = new SaveFileDialog())
            {
                dialog.Title = "Export Monitor Tools diagnostics";
                dialog.Filter = "JSON document (*.json)|*.json";
                dialog.FileName = "monitor-tools-diagnostics-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".json";
                if (dialog.ShowDialog() != DialogResult.OK) return;
                bool includeCapabilities = MessageBox.Show("Include a slower DDC/CI capabilities query? Monitor capability reports can be inaccurate.", "Diagnostics detail", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes;
                Dictionary<string, object> request = new Dictionary<string, object>();
                request["action"] = "diagnostics";
                request["outputPath"] = dialog.FileName;
                request["includeCapabilities"] = includeCapabilities;
                await worker.InvokeAsync(request, 120000);
                if (exiting) return;
                recent = "Diagnostics saved to " + dialog.FileName;
                BuildMenu();
            }
        }
        catch (Exception error) { if (!exiting) MessageBox.Show(error.Message, "Monitor Tools", MessageBoxButtons.OK, MessageBoxIcon.Error); }
        finally { diagnosticsRunning = false; if (!exiting) BuildMenu(); }
    }

    private void DisplayChanged(object sender, EventArgs e) { ScheduleRescan(); }
    private void PowerChanged(object sender, PowerModeChangedEventArgs e) { if (e.Mode == PowerModes.Resume) ScheduleRescan(); }
    private void ScheduleRescan()
    {
        if (exiting || dispatcher.IsDisposed) return;
        if (dispatcher.InvokeRequired)
        {
            try { dispatcher.BeginInvoke(new Action(ScheduleRescan)); }
            catch (ObjectDisposedException) { }
            catch (InvalidOperationException) { }
            return;
        }
        rescanTimer.Stop(); rescanTimer.Start();
    }

    protected override void ExitThreadCore()
    {
        exiting = true;
        pendingProfile = null; pendingMonitorId = null;
        pendingSaveProfile = null; pendingSaveMonitorId = null;
        scanPending = false;
        SystemEvents.DisplaySettingsChanged -= DisplayChanged;
        SystemEvents.PowerModeChanged -= PowerChanged;
        rescanTimer.Dispose();
        worker.Dispose();
        hotkeys.Dispose();
        dispatcher.Dispose();
        icon.Visible = false;
        ContextMenuStrip currentMenu = icon.ContextMenuStrip;
        icon.ContextMenuStrip = null;
        if (currentMenu != null)
        {
            currentMenu.Closed -= ApplyDeferredMenu;
            currentMenu.Dispose();
        }
        if (deferredMenu != null)
        {
            deferredMenu.Closed -= ApplyDeferredMenu;
            deferredMenu.Dispose();
            deferredMenu = null;
        }
        foreach (ContextMenuStrip retiring in retiringMenus.ToArray())
        {
            if (!retiring.IsDisposed) retiring.Dispose();
        }
        retiringMenus.Clear();
        icon.Dispose();
        base.ExitThreadCore();
    }
}

internal sealed class HotkeyWindow : NativeWindow, IDisposable
{
    private const int WmHotkey = 0x0312;
    private const uint ModAlt = 0x0001;
    private const uint ModControl = 0x0002;
    private const uint ModShift = 0x0004;
    private const uint ModWin = 0x0008;
    private readonly HotkeyRegistrationManager registrationManager;
    internal event Action<string> Pressed;
    internal event Action<List<HotkeyFailure>> RegistrationFailed
    {
        add { registrationManager.RegistrationFailed += value; }
        remove { registrationManager.RegistrationFailed -= value; }
    }

    internal HotkeyWindow()
    {
        CreateHandle(new CreateParams());
        registrationManager = new HotkeyRegistrationManager(
            new NativeHotkeyRegistrationBackend(Handle), new WinFormsHotkeyRetryScheduler(), TryParse, 10, 1000);
    }

    internal void Replace(Dictionary<string, string> values)
    {
        registrationManager.Replace(values);
    }

    internal static bool TryParse(string value, out uint modifiers, out uint key)
    {
        modifiers = 0; key = 0;
        if (String.IsNullOrWhiteSpace(value)) return false;
        bool hasBaseKey = false;
        string[] parts = value.ToUpperInvariant().Replace(" ", "").Split('+');
        foreach (string part in parts)
        {
            if (part == "CTRL" || part == "CONTROL") modifiers |= ModControl;
            else if (part == "ALT") modifiers |= ModAlt;
            else if (part == "SHIFT") modifiers |= ModShift;
            else if (part == "WIN" || part == "WINDOWS") modifiers |= ModWin;
            else
            {
                if (hasBaseKey) return false;
                if (part.Length == 1 && part[0] >= '0' && part[0] <= '9') key = (uint)Keys.D0 + (uint)(part[0] - '0');
                else if (part.Length == 1 && part[0] >= 'A' && part[0] <= 'Z') key = (uint)Keys.A + (uint)(part[0] - 'A');
                else
                {
                    Keys parsed;
                    string[] named = { "ENTER", "ESCAPE", "SPACE", "TAB", "BACK", "DELETE", "INSERT", "HOME", "END", "PAGEUP", "PAGEDOWN", "UP", "DOWN", "LEFT", "RIGHT" };
                    bool functionKey = Regex.IsMatch(part, @"\AF(?:[1-9]|1[0-9]|2[0-4])\z");
                    if ((!functionKey && !named.Contains(part)) || !Enum.TryParse<Keys>(part, true, out parsed)) return false;
                    key = (uint)parsed;
                }
                hasBaseKey = true;
            }
        }
        return hasBaseKey && key != 0 && modifiers != 0;
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == WmHotkey)
        {
            string profile;
            if (registrationManager.TryGetProfile(message.WParam.ToInt32(), out profile) && Pressed != null) Pressed(profile);
        }
        base.WndProc(ref message);
    }

    public void Dispose()
    {
        registrationManager.Dispose();
        DestroyHandle();
    }
}

internal sealed class HotkeyFailure
{
    internal readonly string Hotkey;
    internal readonly int NativeError;
    internal readonly int Attempts;
    internal readonly bool Invalid;

    internal HotkeyFailure(string hotkey, int nativeError, int attempts, bool invalid)
    {
        Hotkey = hotkey;
        NativeError = nativeError;
        Attempts = attempts;
        Invalid = invalid;
    }
}

internal delegate bool HotkeyParser(string value, out uint modifiers, out uint key);

internal interface IHotkeyRegistrationBackend
{
    bool Register(int id, uint modifiers, uint key, out int nativeError);
    void Unregister(int id);
}

internal interface IHotkeyRetryScheduler : IDisposable
{
    void Schedule(int delayMilliseconds, Action callback);
    void Cancel();
}

internal sealed class NativeHotkeyRegistrationBackend : IHotkeyRegistrationBackend
{
    private readonly IntPtr window;

    [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr window, int id);

    internal NativeHotkeyRegistrationBackend(IntPtr windowHandle) { window = windowHandle; }

    public bool Register(int id, uint modifiers, uint key, out int nativeError)
    {
        bool registered = RegisterHotKey(window, id, modifiers, key);
        nativeError = registered ? 0 : Marshal.GetLastWin32Error();
        return registered;
    }

    public void Unregister(int id) { UnregisterHotKey(window, id); }
}

internal sealed class WinFormsHotkeyRetryScheduler : IHotkeyRetryScheduler
{
    private readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    private Action callback;

    internal WinFormsHotkeyRetryScheduler()
    {
        timer.Tick += delegate
        {
            timer.Stop();
            Action pending = callback;
            callback = null;
            if (pending != null) pending();
        };
    }

    public void Schedule(int delayMilliseconds, Action scheduledCallback)
    {
        Cancel();
        callback = scheduledCallback;
        timer.Interval = delayMilliseconds;
        timer.Start();
    }

    public void Cancel()
    {
        timer.Stop();
        callback = null;
    }

    public void Dispose()
    {
        Cancel();
        timer.Dispose();
    }
}

internal sealed class HotkeyRegistrationManager : IDisposable
{
    private const uint ModNoRepeat = 0x4000;
    private const int ErrorHotkeyAlreadyRegistered = 1409;

    private sealed class PendingRegistration
    {
        internal int Id;
        internal string Profile;
        internal string Hotkey;
        internal uint Modifiers;
        internal uint Key;
        internal int Attempts;
        internal int LastError;
    }

    private readonly IHotkeyRegistrationBackend backend;
    private readonly IHotkeyRetryScheduler scheduler;
    private readonly HotkeyParser parser;
    private readonly int maxAttempts;
    private readonly int retryDelayMilliseconds;
    private readonly Dictionary<int, string> registrations = new Dictionary<int, string>();
    private readonly Dictionary<int, PendingRegistration> pending = new Dictionary<int, PendingRegistration>();
    private int generation;
    private bool disposed;

    internal event Action<List<HotkeyFailure>> RegistrationFailed;

    internal HotkeyRegistrationManager(IHotkeyRegistrationBackend registrationBackend,
        IHotkeyRetryScheduler retryScheduler, HotkeyParser hotkeyParser, int attempts, int retryDelay)
    {
        if (registrationBackend == null) throw new ArgumentNullException("registrationBackend");
        if (retryScheduler == null) throw new ArgumentNullException("retryScheduler");
        if (hotkeyParser == null) throw new ArgumentNullException("hotkeyParser");
        if (attempts < 1) throw new ArgumentOutOfRangeException("attempts");
        if (retryDelay < 1) throw new ArgumentOutOfRangeException("retryDelay");
        backend = registrationBackend;
        scheduler = retryScheduler;
        parser = hotkeyParser;
        maxAttempts = attempts;
        retryDelayMilliseconds = retryDelay;
    }

    internal void Replace(Dictionary<string, string> values)
    {
        if (disposed) throw new ObjectDisposedException("HotkeyRegistrationManager");
        if (values == null) throw new ArgumentNullException("values");
        generation++;
        scheduler.Cancel();
        foreach (int id in registrations.Keys.ToArray()) backend.Unregister(id);
        registrations.Clear();
        pending.Clear();

        List<HotkeyFailure> failures = new List<HotkeyFailure>();
        int next = 1;
        foreach (KeyValuePair<string, string> pair in values)
        {
            if (String.IsNullOrWhiteSpace(pair.Value)) continue;
            int id = next++;
            uint modifiers; uint key;
            if (!parser(pair.Value, out modifiers, out key))
            {
                failures.Add(new HotkeyFailure(pair.Value, 0, 0, true));
                continue;
            }
            PendingRegistration item = new PendingRegistration {
                Id = id, Profile = pair.Key, Hotkey = pair.Value,
                Modifiers = modifiers | ModNoRepeat, Key = key, Attempts = 1
            };
            int nativeError;
            if (backend.Register(item.Id, item.Modifiers, item.Key, out nativeError)) registrations[item.Id] = item.Profile;
            else
            {
                item.LastError = nativeError;
                if (nativeError == ErrorHotkeyAlreadyRegistered && item.Attempts < maxAttempts) pending[item.Id] = item;
                else failures.Add(ToFailure(item));
            }
        }
        NotifyFailures(failures);
        ScheduleRetry();
    }

    internal bool TryGetProfile(int id, out string profile) { return registrations.TryGetValue(id, out profile); }

    private void ScheduleRetry()
    {
        if (pending.Count == 0 || disposed) return;
        int scheduledGeneration = generation;
        scheduler.Schedule(retryDelayMilliseconds, delegate { Retry(scheduledGeneration); });
    }

    private void Retry(int scheduledGeneration)
    {
        if (disposed || scheduledGeneration != generation) return;
        List<HotkeyFailure> failures = new List<HotkeyFailure>();
        foreach (KeyValuePair<int, PendingRegistration> pair in pending.ToArray())
        {
            PendingRegistration item = pair.Value;
            item.Attempts++;
            int nativeError;
            if (backend.Register(item.Id, item.Modifiers, item.Key, out nativeError))
            {
                registrations[item.Id] = item.Profile;
                pending.Remove(item.Id);
            }
            else
            {
                item.LastError = nativeError;
                if (nativeError != ErrorHotkeyAlreadyRegistered || item.Attempts >= maxAttempts)
                {
                    pending.Remove(item.Id);
                    failures.Add(ToFailure(item));
                }
            }
        }
        NotifyFailures(failures);
        ScheduleRetry();
    }

    private static HotkeyFailure ToFailure(PendingRegistration item)
    {
        return new HotkeyFailure(item.Hotkey, item.LastError, item.Attempts, false);
    }

    private void NotifyFailures(List<HotkeyFailure> failures)
    {
        if (failures.Count > 0 && RegistrationFailed != null) RegistrationFailed(failures);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        generation++;
        scheduler.Cancel();
        foreach (int id in registrations.Keys.ToArray()) backend.Unregister(id);
        registrations.Clear();
        pending.Clear();
        scheduler.Dispose();
    }
}

internal sealed class ProfileEditor : Form
{
    private readonly JavaScriptSerializer json = new JavaScriptSerializer();
    private readonly DataGridView grid = new DataGridView();
    private readonly Dictionary<string, object> original;
    private readonly Dictionary<string, object> baseline;
    private readonly Func<string, string> monitorLabel;
    private readonly Dictionary<string, string> labelToId = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    internal Dictionary<string, object> Result { get; private set; }

    internal ProfileEditor(Dictionary<string, object> source, Func<string, string> labeler, Dictionary<string, string> hotkeys)
        : this(source, labeler, hotkeys, null) { }

    internal ProfileEditor(Dictionary<string, object> source, Func<string, string> labeler, Dictionary<string, string> hotkeys, IEnumerable<string> liveMonitorIds)
    {
        string snapshot = json.Serialize(source ?? new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase));
        original = TrayApplication.NormalizeDictionary(json.Deserialize<Dictionary<string, object>>(snapshot));
        // Untouched copy of the configuration the editor was opened with, for deciding what a save really changed.
        baseline = TrayApplication.NormalizeDictionary(json.Deserialize<Dictionary<string, object>>(snapshot));
        monitorLabel = labeler;
        Text = "Profiles and hotkeys";
        ClientSize = new Size(900, 450);
        MinimumSize = new Size(760, 380);
        StartPosition = FormStartPosition.CenterScreen;
        Font = new Font("Segoe UI", 9);
        Controls.Add(new Label { Text = "One row per monitor assignment. Leave Input, Brightness, and Volume empty to keep that monitor unchanged.", Dock = DockStyle.Top, Height = 50, Padding = new Padding(8, 10, 4, 4) });
        grid.Dock = DockStyle.Fill;
        grid.AllowUserToAddRows = true;
        grid.AllowUserToDeleteRows = true;
        grid.AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill;
        grid.ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.AutoSize;
        grid.Columns.Add("Profile", "Profile name");
        DataGridViewComboBoxColumn monitorColumn = new DataGridViewComboBoxColumn { Name = "Monitor", HeaderText = "Monitor", FlatStyle = FlatStyle.Flat };
        DataGridViewComboBoxColumn inputColumn = new DataGridViewComboBoxColumn { Name = "Input", HeaderText = "Input (optional)", FlatStyle = FlatStyle.Flat };
        inputColumn.Items.AddRange("", "displayport1", "displayport2", "hdmi1", "hdmi2", "0x05", "dvi1", "dvi2", "vga1");
        grid.Columns.Add(monitorColumn); grid.Columns.Add(inputColumn);
        grid.Columns.Add("Brightness", "Brightness 0-100"); grid.Columns.Add("Volume", "Volume 0-100"); grid.Columns.Add("Hotkey", "Hotkey (profile)");
        grid.Columns[0].FillWeight = 20; grid.Columns[1].FillWeight = 24; grid.Columns[2].FillWeight = 18;
        grid.Columns[3].FillWeight = 13; grid.Columns[4].FillWeight = 13; grid.Columns[5].FillWeight = 18;
        Controls.Add(grid);
        FlowLayoutPanel buttons = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 48, FlowDirection = FlowDirection.RightToLeft, Padding = new Padding(8) };
        Button save = new Button { Text = "Save", DialogResult = DialogResult.None, Width = 95 };
        Button cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Width = 95 };
        save.Click += SaveClicked;
        buttons.Controls.Add(save); buttons.Controls.Add(cancel);
        Controls.Add(buttons);
        // Fill must be laid out after the top instructions and bottom actions.
        grid.BringToFront();
        CancelButton = cancel;

        Dictionary<string, object> profiles = MapValue(original, "profiles");
        Dictionary<string, object> monitors = MapValue(original, "monitors");
        HashSet<string> allMonitorIds = new HashSet<string>(monitors.Keys, StringComparer.OrdinalIgnoreCase);
        if (liveMonitorIds != null)
        {
            foreach (string id in liveMonitorIds)
            {
                if (!String.IsNullOrWhiteSpace(id)) allMonitorIds.Add(id);
            }
        }
        foreach (object profileValue in profiles.Values)
        {
            Dictionary<string, object> assignments = profileValue as Dictionary<string, object>;
            if (assignments != null) foreach (string id in assignments.Keys) allMonitorIds.Add(id);
        }
        Dictionary<string, string> normalizedHotkeys = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (hotkeys != null)
        {
            foreach (KeyValuePair<string, string> pair in hotkeys) normalizedHotkeys[pair.Key] = pair.Value;
        }
        Dictionary<string, string> idToLabel = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        Dictionary<string, int> labelCounts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (string id in allMonitorIds)
        {
            string baseLabel = DisplayLabel(id);
            labelCounts[baseLabel] = labelCounts.ContainsKey(baseLabel) ? labelCounts[baseLabel] + 1 : 1;
        }
        monitorColumn.Items.Add("");
        foreach (string id in allMonitorIds)
        {
            string baseLabel = DisplayLabel(id);
            string label = labelCounts[baseLabel] > 1 ? baseLabel + " [" + id + "]" : baseLabel;
            idToLabel[id] = label; labelToId[label] = id; labelToId[id] = id; monitorColumn.Items.Add(label);
        }
        foreach (KeyValuePair<string, object> profile in profiles)
        {
            Dictionary<string, object> assignments = profile.Value as Dictionary<string, object>;
            string hotkey; normalizedHotkeys.TryGetValue(profile.Key, out hotkey);
            IEnumerable<string> rowIds = assignments != null && assignments.Count > 0 ? assignments.Keys :
                (allMonitorIds.Count > 0 ? allMonitorIds.Take(1) : new[] { "" });
            bool first = true;
            foreach (string id in rowIds)
            {
                object assignment = assignments != null && assignments.ContainsKey(id) ? assignments[id] : null;
                Dictionary<string, object> scene = assignment as Dictionary<string, object>;
                string input = scene == null ? Convert.ToString(assignment) : SceneValue(scene, "input");
                DataGridViewComboBoxColumn inputChoices = (DataGridViewComboBoxColumn)grid.Columns[2];
                if (!String.IsNullOrWhiteSpace(input) && !inputChoices.Items.Contains(input)) inputChoices.Items.Add(input);
                grid.Rows.Add(profile.Key, idToLabel.ContainsKey(id) ? idToLabel[id] : id, input,
                    scene == null ? "" : SceneValue(scene, "brightness"), scene == null ? "" : SceneValue(scene, "volume"), first ? hotkey ?? "" : "");
                first = false;
            }
        }
    }

    // A monitor with a blank or missing label is shown by its ID; a blank cell would collide with the empty "no monitor" choice.
    private string DisplayLabel(string id)
    {
        string label = monitorLabel(id);
        return String.IsNullOrWhiteSpace(label) ? id : label;
    }

    private static Dictionary<string, object> MapValue(Dictionary<string, object> parent, string key)
    {
        object value;
        Dictionary<string, object> map;
        return parent.TryGetValue(key, out value) && (map = value as Dictionary<string, object>) != null
            ? map : new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
    }

    private static string SceneValue(Dictionary<string, object> scene, string key)
    {
        object value; return scene != null && scene.TryGetValue(key, out value) ? Convert.ToString(value) : "";
    }

    private void SaveClicked(object sender, EventArgs e)
    {
        try
        {
            Dictionary<string, object> built;
            string problem = TryBuildResult(out built);
            if (problem != null) { MessageBox.Show(this, problem, "Profiles", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            Result = built;
            DialogResult = DialogResult.OK;
            Close();
        }
        catch (Exception error) { MessageBox.Show(this, error.Message, "Profiles", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }

    // Validates the grid and builds the configuration to save. Returns null on success, otherwise the message to show;
    // nothing is modified when a message is returned.
    internal string TryBuildResult(out Dictionary<string, object> result)
    {
        result = null;
        try { result = BuildResult(); return null; }
        catch (InvalidOperationException error) { return error.Message; }
    }

    private Dictionary<string, object> BuildResult()
    {
        Dictionary<string, object> profiles = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
        Dictionary<string, object> hotkeyValues = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
        HashSet<string> namedMonitor = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (DataGridViewRow row in grid.Rows)
        {
            if (row.IsNewRow) continue;
            string label = "Row " + (row.Index + 1);
            string name = Convert.ToString(row.Cells[0].Value).Trim();
            string monitor = Convert.ToString(row.Cells[1].Value).Trim(), input = Convert.ToString(row.Cells[2].Value).Trim();
            string brightness = Convert.ToString(row.Cells[3].Value).Trim(), volume = Convert.ToString(row.Cells[4].Value).Trim();
            string hotkey = Convert.ToString(row.Cells[5].Value).Trim();
            if (name.Length == 0)
            {
                if (monitor.Length == 0 && input.Length == 0 && brightness.Length == 0 && volume.Length == 0 && hotkey.Length == 0) continue;
                throw new InvalidOperationException(label + " has values but no profile name. Enter a profile name or clear the row.");
            }
            if (!Regex.IsMatch(name, "^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$")) throw new InvalidOperationException("Profile names use 1-64 letters, digits, hyphens, or underscores.");
            Dictionary<string, object> assignments;
            if (!profiles.ContainsKey(name)) { assignments = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase); profiles[name] = assignments; }
            else assignments = (Dictionary<string, object>)profiles[name];
            if (hotkey.Length > 0)
            {
                if (hotkeyValues.ContainsKey(name) && !String.Equals(Convert.ToString(hotkeyValues[name]), hotkey, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Use one hotkey per profile.");
                hotkeyValues[name] = hotkey;
            }
            if (monitor.Length == 0 && (input.Length > 0 || brightness.Length > 0 || volume.Length > 0))
                throw new InvalidOperationException(label + " (profile '" + name + "') sets an input, brightness, or volume but has no monitor. Choose a monitor or clear those cells.");
            if (monitor.Length > 0) namedMonitor.Add(name);
            if (monitor.Length == 0 || (input.Length == 0 && brightness.Length == 0 && volume.Length == 0)) continue;
            string stableId;
            if (!labelToId.TryGetValue(monitor, out stableId))
                throw new InvalidOperationException("Unknown monitor '" + monitor + "'.");
            if (assignments.ContainsKey(stableId)) throw new InvalidOperationException("Each profile may assign a monitor only once.");
            int percentage;
            if (brightness.Length > 0 && (!Int32.TryParse(brightness, NumberStyles.None, CultureInfo.InvariantCulture, out percentage) || percentage < 0 || percentage > 100)) throw new InvalidOperationException("Brightness must be 0-100.");
            if (volume.Length > 0 && (!Int32.TryParse(volume, NumberStyles.None, CultureInfo.InvariantCulture, out percentage) || percentage < 0 || percentage > 100)) throw new InvalidOperationException("Volume must be 0-100.");
            if (brightness.Length == 0 && volume.Length == 0) assignments[stableId] = input;
            else
            {
                Dictionary<string, object> scene = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
                if (input.Length > 0) scene["input"] = input;
                if (brightness.Length > 0) scene["brightness"] = Int32.Parse(brightness, NumberStyles.None, CultureInfo.InvariantCulture);
                if (volume.Length > 0) scene["volume"] = Int32.Parse(volume, NumberStyles.None, CultureInfo.InvariantCulture);
                assignments[stableId] = scene;
            }
        }
        if (profiles.Count == 0) throw new InvalidOperationException("Add at least one profile.");
        foreach (KeyValuePair<string, object> profile in profiles)
        {
            Dictionary<string, object> assignments = (Dictionary<string, object>)profile.Value;
            // Allowed: a profile that already was empty when the editor opened (older builds and both validators accept it),
            // and one whose rows all name a monitor with blank values, which means "leave every monitor unchanged".
            if (assignments.Count == 0 && !namedMonitor.Contains(profile.Key) && !WasEmptyProfile(profile.Key))
                throw new InvalidOperationException("Profile '" + profile.Key + "' has no monitor assignments. Choose a monitor for it, or delete the profile's rows.");
        }
        // Hotkeys must parse with the parser the tray registers with, and two profiles cannot share a key combination.
        Dictionary<ulong, string> claimed = new Dictionary<ulong, string>();
        foreach (KeyValuePair<string, object> pair in hotkeyValues)
        {
            string text = Convert.ToString(pair.Value);
            uint modifiers, key;
            if (!HotkeyWindow.TryParse(text, out modifiers, out key))
                throw new InvalidOperationException("Hotkey '" + text + "' for profile '" + pair.Key + "' is not valid. Use at least one modifier (Ctrl, Alt, Shift, Win) and one key, for example Ctrl+Alt+1.");
            ulong combination = ((ulong)modifiers << 32) | key;
            string other;
            if (claimed.TryGetValue(combination, out other))
                throw new InvalidOperationException("Profiles '" + other + "' and '" + pair.Key + "' both use the hotkey " + text + ". Give each profile its own key combination.");
            claimed[combination] = pair.Key;
        }
        original["profiles"] = profiles;
        original["hotkeys"] = hotkeyValues;
        object settingsValue;
        Dictionary<string, object> settings;
        if (original.TryGetValue("settings", out settingsValue) && (settings = settingsValue as Dictionary<string, object>) != null)
            settings.Remove("hotkeys");
        InvalidateCalibrations(profiles);
        return original;
    }

    private static string ProfileInput(Dictionary<string, object> profiles, string profileName, string monitorId)
    {
        object profileValue, assignment;
        Dictionary<string, object> profile;
        if (!profiles.TryGetValue(profileName, out profileValue) || (profile = profileValue as Dictionary<string, object>) == null || !profile.TryGetValue(monitorId, out assignment)) return null;
        Dictionary<string, object> scene = assignment as Dictionary<string, object>;
        return scene == null ? Convert.ToString(assignment) : SceneValue(scene, "input");
    }

    private void InvalidateCalibrations(Dictionary<string, object> profiles)
    {
        Dictionary<string, object> monitors = MapValue(original, "monitors");
        foreach (KeyValuePair<string, object> monitorPair in monitors)
        {
            Dictionary<string, object> monitor = monitorPair.Value as Dictionary<string, object>;
            if (monitor == null) continue;
            object calibrationValue;
            Dictionary<string, object> calibration;
            if (!monitor.TryGetValue("calibration", out calibrationValue) || (calibration = calibrationValue as Dictionary<string, object>) == null) continue;
            string thisInput = ProfileInput(profiles, "this-pc", monitorPair.Key);
            string otherInput = ProfileInput(profiles, "other-pc", monitorPair.Key);
            if (!String.Equals(SceneValue(calibration, "thisInput"), thisInput, StringComparison.OrdinalIgnoreCase) ||
                !String.Equals(SceneValue(calibration, "otherInput"), otherInput, StringComparison.OrdinalIgnoreCase))
            {
                calibration["status"] = "untested"; calibration["verifiedAt"] = null;
                calibration["thisInput"] = thisInput; calibration["otherInput"] = otherInput;
            }
        }
        // The whole-profile record is only stale when the assignments of the profiles it tested changed (or one was removed).
        object fullValue;
        Dictionary<string, object> full;
        if (original.TryGetValue("profileCalibration", out fullValue) && (full = fullValue as Dictionary<string, object>) != null &&
            CalibratedProfilesChanged(full, profiles))
        {
            full["status"] = "untested"; full["verifiedAt"] = null;
        }
    }

    private bool WasEmptyProfile(string name)
    {
        foreach (KeyValuePair<string, object> profile in MapValue(baseline, "profiles"))
        {
            if (!String.Equals(profile.Key, name, StringComparison.OrdinalIgnoreCase)) continue;
            Dictionary<string, object> assignments = profile.Value as Dictionary<string, object>;
            return assignments != null && assignments.Count == 0;
        }
        return false;
    }

    private bool CalibratedProfilesChanged(Dictionary<string, object> record, Dictionary<string, object> profiles)
    {
        Dictionary<string, object> before = MapValue(baseline, "profiles");
        string thisName = SceneValue(record, "thisProfile"), testName = SceneValue(record, "testProfile");
        foreach (string name in new[] { String.IsNullOrWhiteSpace(thisName) ? "this-pc" : thisName.Trim(), String.IsNullOrWhiteSpace(testName) ? "other-pc" : testName.Trim() })
            if (!String.Equals(ProfileSignature(before, name), ProfileSignature(profiles, name), StringComparison.Ordinal)) return true;
        return false;
    }

    // Canonical text of a profile's effective assignments (input, brightness, volume per monitor); null when the profile is absent.
    private static string ProfileSignature(Dictionary<string, object> profiles, string name)
    {
        foreach (KeyValuePair<string, object> profile in profiles)
        {
            if (!String.Equals(profile.Key, name, StringComparison.OrdinalIgnoreCase)) continue;
            Dictionary<string, object> assignments = profile.Value as Dictionary<string, object>;
            if (assignments == null) return "";
            List<string> parts = new List<string>();
            foreach (KeyValuePair<string, object> assignment in assignments)
            {
                Dictionary<string, object> scene = assignment.Value as Dictionary<string, object>;
                string input = scene == null ? Convert.ToString(assignment.Value) : SceneValue(scene, "input");
                parts.Add(assignment.Key.ToLowerInvariant() + "=" + (input ?? "").Trim().ToLowerInvariant() + "|" +
                    NormalizedNumber(scene == null ? "" : SceneValue(scene, "brightness")) + "|" + NormalizedNumber(scene == null ? "" : SceneValue(scene, "volume")));
            }
            parts.Sort(StringComparer.Ordinal);
            return String.Join(";", parts.ToArray());
        }
        return null;
    }

    private static string NormalizedNumber(string value)
    {
        int number;
        string trimmed = (value ?? "").Trim();
        return Int32.TryParse(trimmed, NumberStyles.None, CultureInfo.InvariantCulture, out number)
            ? number.ToString(CultureInfo.InvariantCulture)
            : trimmed;
    }
}
