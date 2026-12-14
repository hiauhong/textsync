using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Windows.Automation;

namespace TextSync.Host;

internal enum DiagnosticsLevel
{
    Info,
    Warning,
    Error,
}

internal static class WindowsDiagnostics
{
    private const string EventSource = "TextSync";
    private const string EventLogName = "Application";
    private static readonly object SyncRoot = new();
    private static readonly string LogDirectory =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TextSync", "Logs");

    private static string CurrentLogFilePath =>
        Path.Combine(LogDirectory, $"textsync-{DateTime.Now:yyyy-MM-dd}.log");

    public static string LogFilePath => CurrentLogFilePath;

    public static void LogInfo(string message) => Log(DiagnosticsLevel.Info, message);

    public static void LogWarning(string message) => Log(DiagnosticsLevel.Warning, message);

    public static void LogError(string message, Exception? exception = null)
    {
        var fullMessage = exception == null
            ? message
            : $"{message} | {exception.GetType().Name}: {exception.Message}";
        Log(DiagnosticsLevel.Error, fullMessage);
    }

    public static IReadOnlyList<string> BuildDiagnosticsLines(string? lastAction = null)
    {
        var snapshot = CaptureForegroundSnapshot();
        var lines = new List<string>
        {
            $"AX trusted: {(IsAccessibilityReady() ? "yes" : "no")}"
        };

        if (snapshot is not null)
        {
            lines.Add($"Frontmost app: {snapshot.ProcessName}");
        }

        lines.Add($"Focused role: {snapshot?.FocusedRole ?? "unknown"}");

        if (!string.IsNullOrWhiteSpace(lastAction))
        {
            lines.Add($"Last action: {lastAction}");
        }

        return lines;
    }

    public static bool IsElevated()
    {
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            var principal = new WindowsPrincipal(identity);
            return principal.IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch
        {
            return false;
        }
    }

    private static void Log(DiagnosticsLevel level, string message)
    {
        var line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} [{level}] {message}";
        WriteToDebugOutput(line);
        WriteToFile(line);
        WriteToEventLog(level, message);
    }

    private static void WriteToFile(string line)
    {
        try
        {
            lock (SyncRoot)
            {
                Directory.CreateDirectory(LogDirectory);
                File.AppendAllText(CurrentLogFilePath, line + Environment.NewLine, Encoding.UTF8);
            }
        }
        catch
        {
            // Avoid breaking the app because diagnostics persistence failed.
        }
    }

    private static void WriteToEventLog(DiagnosticsLevel level, string message)
    {
        try
        {
            if (!EventLog.SourceExists(EventSource))
            {
                if (!IsElevated())
                {
                    return;
                }

                EventLog.CreateEventSource(EventSource, EventLogName);
            }

            var eventType = level switch
            {
                DiagnosticsLevel.Warning => EventLogEntryType.Warning,
                DiagnosticsLevel.Error => EventLogEntryType.Error,
                _ => EventLogEntryType.Information,
            };

            EventLog.WriteEntry(EventSource, message, eventType);
        }
        catch
        {
            // Event log registration often requires elevation. File logging remains the primary sink.
        }
    }

    private static void WriteToDebugOutput(string message)
    {
        try
        {
            OutputDebugString(message);
        }
        catch
        {
            // Ignore debug output failures.
        }
    }

    public static ForegroundSnapshot? CaptureForegroundSnapshot()
    {
        var hwnd = GetForegroundWindow();
        if (hwnd == nint.Zero)
        {
            return null;
        }

        GetWindowThreadProcessId(hwnd, out var pid);
        if (pid == 0)
        {
            return null;
        }

        try
        {
            using var process = Process.GetProcessById((int)pid);
            return new ForegroundSnapshot(
                hwnd,
                pid,
                process.ProcessName,
                GetWindowTitle(hwnd),
                TryGetFocusedRole());
        }
        catch
        {
            return null;
        }
    }

    private static bool IsAccessibilityReady()
    {
        try
        {
            _ = AutomationElement.FocusedElement;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string? TryGetFocusedRole()
    {
        try
        {
            var focusedElement = AutomationElement.FocusedElement;
            if (focusedElement is null)
            {
                return null;
            }

            var localizedControlType = focusedElement.Current.LocalizedControlType;
            if (!string.IsNullOrWhiteSpace(localizedControlType))
            {
                return localizedControlType;
            }

            return focusedElement.Current.ControlType.ProgrammaticName;
        }
        catch (ElementNotAvailableException)
        {
            return null;
        }
        catch (COMException)
        {
            return null;
        }
        catch (InvalidOperationException)
        {
            return null;
        }
    }

    private static string GetWindowTitle(nint hwnd)
    {
        var sb = new StringBuilder(512);
        return GetWindowText(hwnd, sb, sb.Capacity) > 0 ? sb.ToString() : string.Empty;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern void OutputDebugString(string lpOutputString);

    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(nint hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetWindowText(nint hWnd, StringBuilder lpString, int nMaxCount);

    internal sealed record ForegroundSnapshot(
        nint Hwnd,
        uint ProcessId,
        string ProcessName,
        string WindowTitle,
        string? FocusedRole);
}
