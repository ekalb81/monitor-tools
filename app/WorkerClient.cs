using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

internal interface IWorkerConnection : IDisposable
{
    Task WriteLineAsync(string line);
    Task<string> ReadLineAsync(int maximumBytes);
    string ErrorText { get; }
    bool HasExited { get; }
    void Kill();
}

internal interface IWorkerConnectionFactory
{
    IWorkerConnection Start(string root);
}

internal sealed class WorkerRequestException : InvalidOperationException
{
    internal string Payload { get; private set; }

    internal WorkerRequestException(string message, string payload) : base(message)
    {
        Payload = payload;
    }
}

internal sealed class WorkerClient : IDisposable
{
    private const int MaximumQueuedRequests = 64;
    private const int MaximumRequestBytes = 1024 * 1024;
    private const int MaximumResponseBytes = 4 * 1024 * 1024;

    private sealed class WorkItem
    {
        internal Dictionary<string, object> Request;
        internal int Timeout;
        internal TaskCompletionSource<string> Completion;
        internal string ListKey;
    }

    private readonly string root;
    private readonly IWorkerConnectionFactory factory;
    private readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = MaximumResponseBytes };
    private readonly object gate = new object();
    private readonly Queue<WorkItem> priority = new Queue<WorkItem>();
    private readonly Queue<WorkItem> normal = new Queue<WorkItem>();
    private readonly Dictionary<string, WorkItem> pendingLists = new Dictionary<string, WorkItem>(StringComparer.Ordinal);
    // Receives the standard-error text of a worker that was found exited while idle and replaced.
    internal Action<string> IdleExitObserved;
    private IWorkerConnection connection;
    private WorkItem current;
    private bool pumping;
    private bool disposed;
    private int connectionGeneration;

    internal WorkerClient(string applicationRoot) : this(applicationRoot, new ProcessWorkerConnectionFactory()) { }

    internal WorkerClient(string applicationRoot, IWorkerConnectionFactory connectionFactory)
    {
        if (String.IsNullOrWhiteSpace(applicationRoot)) throw new ArgumentNullException("applicationRoot");
        if (connectionFactory == null) throw new ArgumentNullException("connectionFactory");
        root = Path.GetFullPath(applicationRoot);
        factory = connectionFactory;
    }

    internal Task<string> InvokeAsync(Dictionary<string, object> request, int timeout)
    {
        if (request == null) throw new ArgumentNullException("request");
        if (timeout < 1) throw new ArgumentOutOfRangeException("timeout");
        Dictionary<string, object> copy = new Dictionary<string, object>(request, StringComparer.OrdinalIgnoreCase);
        TaskCompletionSource<string> completion = new TaskCompletionSource<string>();
        WorkItem item = new WorkItem { Request = copy, Timeout = timeout, Completion = completion };
        lock (gate)
        {
            if (disposed) throw new ObjectDisposedException("WorkerClient");
            string action = GetString(copy, "action");
            bool isList = String.Equals(action, "list", StringComparison.OrdinalIgnoreCase);
            string listKey = isList ? GetListKey(copy) : null;
            WorkItem existing;
            if (listKey != null && pendingLists.TryGetValue(listKey, out existing)) return existing.Completion.Task;
            if (priority.Count + normal.Count >= MaximumQueuedRequests)
            {
                completion.SetException(new InvalidOperationException("Too many Monitor Tools operations are queued."));
                return completion.Task;
            }
            if (String.Equals(action, "profile", StringComparison.OrdinalIgnoreCase)) priority.Enqueue(item);
            else
            {
                normal.Enqueue(item);
                if (listKey != null)
                {
                    item.ListKey = listKey;
                    pendingLists[listKey] = item;
                }
            }
            if (!pumping)
            {
                pumping = true;
                Task.Run((Func<Task>)PumpAsync);
            }
        }
        return completion.Task;
    }

    private async Task PumpAsync()
    {
        while (true)
        {
            WorkItem item;
            lock (gate)
            {
                if (disposed) { pumping = false; return; }
                if (priority.Count > 0) item = priority.Dequeue();
                else if (normal.Count > 0)
                {
                    item = normal.Dequeue();
                    WorkItem existing;
                    if (item.ListKey != null && pendingLists.TryGetValue(item.ListKey, out existing) && Object.ReferenceEquals(existing, item))
                        pendingLists.Remove(item.ListKey);
                }
                else { pumping = false; return; }
                current = item;
            }
            try
            {
                string result = await DispatchAsync(item).ConfigureAwait(false);
                item.Completion.TrySetResult(result);
            }
            catch (Exception error)
            {
                item.Completion.TrySetException(error);
            }
            finally
            {
                lock (gate) { if (Object.ReferenceEquals(current, item)) current = null; }
            }
        }
    }

    private async Task<string> DispatchAsync(WorkItem item)
    {
        string id = Guid.NewGuid().ToString("N");
        item.Request["id"] = id;
        string line = json.Serialize(item.Request);
        if (Encoding.UTF8.GetByteCount(line) > MaximumRequestBytes) throw new InvalidOperationException("The Monitor Tools request is too large.");

        IWorkerConnection active = null;
        int generation;
        lock (gate) { generation = connectionGeneration; }
        Task<string> exchange = Task.Run(async delegate {
            active = EnsureConnection(generation);
            return await ExchangeAsync(active, line).ConfigureAwait(false);
        });
        CancellationTokenSource timeoutCancellation = new CancellationTokenSource();
        Task timeoutTask = Task.Delay(item.Timeout, timeoutCancellation.Token);
        Task winner = await Task.WhenAny(exchange, timeoutTask).ConfigureAwait(false);
        if (Object.ReferenceEquals(winner, exchange)) timeoutCancellation.Cancel();
        timeoutCancellation.Dispose();
        if (!Object.ReferenceEquals(winner, exchange))
        {
            Task ignoredTask = exchange.ContinueWith(delegate(Task<string> failed) { Exception ignored = failed.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
            string details = ResetConnection(active, generation);
            FailQueued("The Monitor Tools worker was restarted after a timeout; queued operations were canceled.");
            throw new TimeoutException("The monitor operation timed out. Its hardware result is unknown and it was not retried." + FormatDetails(details));
        }

        string responseLine;
        try { responseLine = await exchange.ConfigureAwait(false); }
        catch (Exception error)
        {
            string details = ResetConnection(active, generation);
            FailQueued("The Monitor Tools worker stopped; queued operations were canceled.");
            if (error is InvalidDataException) throw;
            throw new InvalidOperationException("The Monitor Tools worker stopped before replying. The operation was not retried." + FormatDetails(details), error);
        }
        if (responseLine == null)
        {
            string details = ResetConnection(active, generation);
            FailQueued("The Monitor Tools worker stopped; queued operations were canceled.");
            throw new InvalidOperationException("The Monitor Tools worker closed unexpectedly. The operation was not retried." + FormatDetails(details));
        }
        Dictionary<string, object> response;
        try { response = json.Deserialize<Dictionary<string, object>>(responseLine); }
        catch (Exception error)
        {
            ResetConnection(active, generation);
            FailQueued("The Monitor Tools worker returned invalid data; queued operations were canceled.");
            throw new InvalidDataException("The Monitor Tools worker returned invalid JSON.", error);
        }
        if (response == null || !String.Equals(GetString(response, "id"), id, StringComparison.Ordinal))
        {
            ResetConnection(active, generation);
            FailQueued("The Monitor Tools worker response did not match its request; queued operations were canceled.");
            throw new InvalidDataException("The Monitor Tools worker returned a mismatched response.");
        }
        string payload = GetString(response, "payload") ?? "";
        object successValue;
        bool success = response.TryGetValue("success", out successValue) && Convert.ToBoolean(successValue);
        if (!success)
        {
            string message = GetString(response, "error");
            if (String.IsNullOrWhiteSpace(message)) message = "The Monitor Tools worker rejected the operation.";
            throw new WorkerRequestException(message, payload);
        }
        return payload;
    }

    private static async Task<string> ExchangeAsync(IWorkerConnection active, string line)
    {
        await active.WriteLineAsync(line).ConfigureAwait(false);
        return await active.ReadLineAsync(MaximumResponseBytes).ConfigureAwait(false);
    }

    // Called before any byte of the current request is written. A worker that exited while
    // idle never saw this request, so starting a fresh one here is not a replay.
    private IWorkerConnection EnsureConnection(int expectedGeneration)
    {
        IWorkerConnection exited = null;
        lock (gate)
        {
            if (disposed) throw new ObjectDisposedException("WorkerClient");
            if (connectionGeneration != expectedGeneration) throw new InvalidOperationException("The worker start was canceled.");
            if (connection != null)
            {
                bool alive;
                try { alive = !connection.HasExited; } catch { alive = false; }
                if (alive) return connection;
                exited = connection; connection = null;
            }
        }
        if (exited != null)
        {
            // The request proceeds on a fresh worker, so report why the old one ended instead of losing it.
            Action<string> observer = IdleExitObserved;
            if (observer != null) { try { observer(exited.ErrorText ?? ""); } catch { } }
            try { exited.Kill(); } catch { }
            try { exited.Dispose(); } catch { }
        }
        IWorkerConnection candidate = factory.Start(root);
        lock (gate)
        {
            if (disposed || connectionGeneration != expectedGeneration)
            {
                try { candidate.Kill(); } catch { }
                candidate.Dispose();
                throw new InvalidOperationException("The worker start was canceled.");
            }
            if (connection == null) connection = candidate;
            else candidate.Dispose();
            return connection;
        }
    }

    private string ResetConnection(IWorkerConnection expected, int expectedGeneration)
    {
        IWorkerConnection stopped = null;
        lock (gate)
        {
            if (connectionGeneration == expectedGeneration) connectionGeneration++;
            if (expected == null || Object.ReferenceEquals(connection, expected)) { stopped = connection; connection = null; }
        }
        if (stopped == null) return "";
        try { stopped.Kill(); } catch { }
        string details = stopped.ErrorText;
        try { stopped.Dispose(); } catch { }
        return details;
    }

    private void FailQueued(string message)
    {
        List<WorkItem> canceled = new List<WorkItem>();
        lock (gate)
        {
            while (priority.Count > 0) canceled.Add(priority.Dequeue());
            while (normal.Count > 0) canceled.Add(normal.Dequeue());
            pendingLists.Clear();
        }
        foreach (WorkItem item in canceled) item.Completion.TrySetException(new InvalidOperationException(message));
    }

    private static string GetListKey(Dictionary<string, object> request)
    {
        bool includeCapabilities;
        bool includeCurrentInput;
        if (!TryGetBooleanFlag(request, "includeCapabilities", out includeCapabilities) ||
            !TryGetBooleanFlag(request, "includeCurrentInput", out includeCurrentInput))
            return null;
        return includeCapabilities + ":" + includeCurrentInput;
    }

    private static bool TryGetBooleanFlag(Dictionary<string, object> values, string name, out bool flag)
    {
        object value;
        if (!values.TryGetValue(name, out value) || value == null)
        {
            flag = false;
            return true;
        }
        if (value is bool)
        {
            flag = (bool)value;
            return true;
        }
        return Boolean.TryParse(Convert.ToString(value, CultureInfo.InvariantCulture), out flag);
    }

    private static string GetString(Dictionary<string, object> value, string name)
    {
        object item;
        return value.TryGetValue(name, out item) && item != null ? Convert.ToString(item) : null;
    }

    private static string FormatDetails(string value)
    {
        if (String.IsNullOrWhiteSpace(value)) return "";
        value = value.Replace('\r', ' ').Replace('\n', ' ').Trim();
        if (value.Length > 500) value = value.Substring(0, 500) + "…";
        return " Worker detail: " + value;
    }

    public void Dispose()
    {
        IWorkerConnection stopped;
        WorkItem active;
        List<WorkItem> canceled = new List<WorkItem>();
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            connectionGeneration++;
            stopped = connection; connection = null;
            active = current;
            while (priority.Count > 0) canceled.Add(priority.Dequeue());
            while (normal.Count > 0) canceled.Add(normal.Dequeue());
            pendingLists.Clear();
        }
        ObjectDisposedException error = new ObjectDisposedException("WorkerClient");
        if (active != null) active.Completion.TrySetException(error);
        foreach (WorkItem item in canceled) item.Completion.TrySetException(error);
        if (stopped != null)
        {
            try { stopped.Kill(); } catch { }
            try { stopped.Dispose(); } catch { }
        }
    }
}

internal sealed class ProcessWorkerConnectionFactory : IWorkerConnectionFactory
{
    public IWorkerConnection Start(string root) { return new ProcessWorkerConnection(root); }
}

internal sealed class ProcessWorkerConnection : IWorkerConnection
{
    private readonly Process process;
    private readonly StreamWriter input;
    private readonly TextReader output;
    private string outputCarry = "";
    private readonly object errorGate = new object();
    private readonly StringBuilder errors = new StringBuilder();
    private readonly ManualResetEventSlim errorClosed;

    internal ProcessWorkerConnection(string root)
    {
        string executable = Path.Combine(root, "app", "MonitorTools.Worker.exe");
        if (!File.Exists(executable)) throw new FileNotFoundException("MonitorTools.Worker.exe is not installed.", executable);
        int parentId;
        long startTicks;
        using (Process parent = Process.GetCurrentProcess())
        {
            parentId = parent.Id;
            try { startTicks = parent.StartTime.ToUniversalTime().Ticks; }
            catch { startTicks = DateTime.UtcNow.Ticks; }
        }
        ProcessStartInfo start = new ProcessStartInfo(executable,
            "--parent " + parentId + " --parent-start " + startTicks);
        start.UseShellExecute = false;
        start.CreateNoWindow = true;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        start.StandardOutputEncoding = new UTF8Encoding(false);
        start.StandardErrorEncoding = new UTF8Encoding(false);
        start.WorkingDirectory = root;
        errorClosed = new ManualResetEventSlim(false);
        process = Process.Start(start);
        input = new StreamWriter(process.StandardInput.BaseStream, new UTF8Encoding(false));
        input.AutoFlush = true;
        output = process.StandardOutput;
        process.ErrorDataReceived += ErrorReceived;
        process.BeginErrorReadLine();
    }

    internal ProcessWorkerConnection(TextReader outputReader, string errorText)
    {
        if (outputReader == null) throw new ArgumentNullException("outputReader");
        output = outputReader;
        if (!String.IsNullOrEmpty(errorText)) errors.Append(errorText);
    }

    public Task WriteLineAsync(string line) { return input == null ? Task.FromResult(0) : input.WriteLineAsync(line); }
    public async Task<string> ReadLineAsync(int maximumBytes)
    {
        StringBuilder line = new StringBuilder();
        int byteCount = 0;
        char[] buffer = new char[4096];
        while (true)
        {
            string value;
            if (outputCarry.Length > 0) { value = outputCarry; outputCarry = ""; }
            else
            {
                int count = await output.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false);
                if (count == 0) return null;
                value = new string(buffer, 0, count);
            }
            int newline = value.IndexOf('\n');
            string part = newline >= 0 ? value.Substring(0, newline) : value;
            if (newline >= 0 && part.EndsWith("\r", StringComparison.Ordinal)) part = part.Substring(0, part.Length - 1);
            byteCount += Encoding.UTF8.GetByteCount(part);
            if (byteCount > maximumBytes) throw new InvalidDataException("The Monitor Tools worker response exceeded 4 MiB.");
            line.Append(part);
            if (newline >= 0)
            {
                if (newline == 0 && line.Length > 0 && line[line.Length - 1] == '\r') line.Length--;
                outputCarry = value.Substring(newline + 1);
                return line.ToString();
            }
        }
    }

    private void ErrorReceived(object sender, DataReceivedEventArgs e)
    {
        if (e.Data == null)
        {
            if (errorClosed != null)
            {
                try { errorClosed.Set(); }
                catch (ObjectDisposedException) { }
            }
            return;
        }
        lock (errorGate)
        {
            if (errors.Length < 8192) errors.AppendLine(e.Data);
        }
    }

    public string ErrorText
    {
        get
        {
            if (process != null && errorClosed != null)
            {
                bool exited = false;
                try { exited = process.HasExited; } catch { }
                if (exited)
                {
                    try { errorClosed.Wait(250); }
                    catch (ObjectDisposedException) { }
                }
            }
            lock (errorGate) { return errors.ToString(); }
        }
    }

    public bool HasExited { get { return process == null || process.HasExited; } }

    public void Kill()
    {
        if (process != null && !process.HasExited)
        {
            process.Kill();
            process.WaitForExit(2000);
        }
    }

    public void Dispose()
    {
        try { if (input != null) input.Close(); } catch { }
        if (process != null)
        {
            try { if (!process.HasExited) process.WaitForExit(1000); } catch { }
            try { process.CancelErrorRead(); } catch { }
            process.Dispose();
        }
        if (errorClosed != null) errorClosed.Dispose();
    }
}
