using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;

#if WINDOWS
using System.Windows.Automation;
#endif

namespace TextSync;

/// <summary>UI Automation-based text injector using ValuePattern for better compatibility with various applications.</summary>
#if WINDOWS
public sealed class WindowsUIAutomationTextInjector : ITextInjector
{
    private readonly Control _invoker;
    private readonly string _ourProcessName;

    public WindowsUIAutomationTextInjector(Control invoker)
    {
        _invoker = invoker;
        _ourProcessName = Process.GetCurrentProcess().ProcessName;
    }

    public bool TryApplyText(string text)
    {
        if (_invoker.InvokeRequired)
            return (bool)_invoker.Invoke(() => TryApplyTextCore(text));
        return TryApplyTextCore(text);
    }

    private bool TryApplyTextCore(string text)
    {
        try
        {
            if (IsForegroundOurProcess())
                return false;

            // 优先使用模拟键盘输入
            if (TrySendTextWithKeyboard(text))
                return true;

            // Try UI Automation as second option
            if (TryApplyTextWithUIAutomation(text))
                return true;

            // Fallback to clipboard method if all else fails
            return PasteWithClipboard(text);
        }
        catch
        {
            return false;
        }
    }

    private bool IsForegroundOurProcess()
    {
        try
        {
            var hwnd = GetForegroundWindow();
            var pid = 0u;
            _ = GetWindowThreadProcessId(hwnd, ref pid);
            using var p = Process.GetProcessById((int)pid);
            return string.Equals(p.ProcessName, _ourProcessName, StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    private bool TryApplyTextWithUIAutomation(string text)
    {
        try
        {
            var foregroundHandle = GetForegroundWindow();
            if (foregroundHandle == IntPtr.Zero)
                return false;

            var foregroundElement = AutomationElement.FromHandle(foregroundHandle);
            if (foregroundElement == null)
                return false;

            // Find the focused element
            var focusedElement = foregroundElement.FindFirst(TreeScope.Descendants, new PropertyCondition(AutomationElement.IsFocusedProperty, true));
            if (focusedElement == null)
                focusedElement = foregroundElement;

            // Try to use ValuePattern if available
            if (focusedElement.TryGetCurrentPattern(ValuePattern.Pattern, out var pattern))
            {
                var valuePattern = (ValuePattern)pattern;
                if (valuePattern.Current.IsReadOnly == false)
                {
                    valuePattern.SetValue(text);
                    return true;
                }
            }

            // Try to use TextPattern if available
            if (focusedElement.TryGetCurrentPattern(TextPattern.Pattern, out pattern))
            {
                var textPattern = (TextPattern)pattern;
                // 直接发送文本，不在选择所有文本，这样会在当前光标位置插入文本
                SendKeys.SendWait(text);
                return true;
            }

            return false;
        }
        catch
        {
            return false;
        }
    }

    private static bool PasteWithClipboard(string text)
    {
        var old = SafeClipboardGetText();
        try
        {
            Clipboard.SetText(text);
            // 直接粘贴，不在选择所有文本，这样会在当前光标位置插入文本
            SendKeys.SendWait("^v");
            return true;
        }
        finally
        {
            try
            {
                if (!string.IsNullOrEmpty(old))
                    Clipboard.SetText(old);
            }
            catch
            {
                /* ignore */
            }
        }
    }

    private static bool TrySendTextWithKeyboard(string text)
    {
        try
        {
            // 使用SendKeys.SendWait模拟键盘输入
            // 对于特殊字符，SendKeys会自动处理
            SendKeys.SendWait(text);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string SafeClipboardGetText()
    {
        try
        {
            return Clipboard.GetText();
        }
        catch
        {
            return "";
        }
    }

    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(nint hWnd, ref uint lpdwProcessId);
}
#endif
