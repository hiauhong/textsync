using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using TextSync.Core;

namespace TextSync.Host
{
    public sealed class WindowsTextInjector : ITextInjector
    {
        /// <summary>
        /// 剪贴板粘贴后等目标进程真正消费完再还原的时长。
        /// 目标读剪贴板是异步的，还原太早会让它读到旧内容。
        /// </summary>
        private const int ClipboardConsumeDelayMs = 250;

        private readonly string _ourProcessName;

        public WindowsTextInjector()
        {
            _ourProcessName = Process.GetCurrentProcess().ProcessName;
        }

        public bool InjectText(string text)
        {
            if (string.IsNullOrEmpty(text))
            {
                return true;
            }

            try
            {
                var snapshot = WindowsDiagnostics.CaptureForegroundSnapshot();
                LogInjectionSnapshot(snapshot, text.Length);

                if (snapshot is null)
                {
                    WindowsDiagnostics.LogWarning("上屏取消: 未获取到前台窗口");
                    return false;
                }

                if (IsOurProcess(snapshot))
                {
                    WindowsDiagnostics.LogWarning("上屏取消: 前台窗口仍是 TextSync 自身");
                    return false;
                }

                // 门禁：确认焦点是不是真的能接收文本。
                //
                // 关键：**「拿不到判据」不能当成「拒绝上屏」** —— 那会把整个功能卡死。
                // Mac 端就这么踩过一次：焦点查询失败 → 每次都拒绝 → 一个字都上不去，
                // 而旧代码从来不查焦点，所以那个函数一直坏着也没人发现。
                var verdict = ResolveEditableTarget(out var target, out var reason);
                if (verdict == EditableTarget.NotEditable)
                {
                    WindowsDiagnostics.LogWarning($"已拒绝上屏: {reason}");
                    return false;
                }
                if (verdict == EditableTarget.Unknown)
                {
                    WindowsDiagnostics.LogWarning($"无法确认焦点是否可编辑（{reason}），按旧行为直接输入");
                    target = null;
                }

                if (TrySendInputVerified(text, target))
                {
                    WindowsDiagnostics.LogInfo($"上屏成功: mode=sendinput, len={text.Length}, target={snapshot.ProcessName}, pid={snapshot.ProcessId}");
                    return true;
                }

                if (TryPasteWithClipboard(text, snapshot))
                {
                    WindowsDiagnostics.LogInfo($"上屏成功: mode=clipboard, len={text.Length}, target={snapshot.ProcessName}, pid={snapshot.ProcessId}");
                    return true;
                }

                WindowsDiagnostics.LogWarning($"上屏失败: len={text.Length}, target={snapshot.ProcessName}, pid={snapshot.ProcessId}");
                return false;
            }
            catch (Exception ex)
            {
                WindowsDiagnostics.LogError("上屏异常", ex);
                return false;
            }
        }

        /// <summary>焦点可编辑性的判定结果。</summary>
        private enum EditableTarget
        {
            /// <summary>确认是可编辑控件。</summary>
            Editable,

            /// <summary>确认不是（或已禁用 / 只读）。</summary>
            NotEditable,

            /// <summary>拿不到判据，无法判断 —— 此时不应拒绝上屏。</summary>
            Unknown,
        }

        /// <summary>
        /// 判断当前焦点是不是真的能接收文本。
        /// </summary>
        private static EditableTarget ResolveEditableTarget(out AutomationElement? target, out string reason)
        {
            target = null;

            AutomationElement? focused;
            try
            {
                focused = AutomationElement.FocusedElement;
            }
            catch (ElementNotAvailableException)
            {
                reason = "拿不到焦点元素";
                return EditableTarget.Unknown;
            }
            catch (COMException)
            {
                reason = "拿不到焦点元素（目标进程无响应）";
                return EditableTarget.Unknown;
            }
            catch (InvalidOperationException)
            {
                reason = "拿不到焦点元素";
                return EditableTarget.Unknown;
            }

            if (focused is null)
            {
                reason = "拿不到焦点元素";
                return EditableTarget.Unknown;
            }

            AutomationElement.AutomationElementInformation current;
            try
            {
                current = focused.Current;
            }
            catch (ElementNotAvailableException)
            {
                reason = "焦点元素已消失";
                return EditableTarget.Unknown;
            }

            if (!current.IsEnabled)
            {
                reason = "焦点控件已被禁用";
                return EditableTarget.NotEditable;
            }

            // IsReadOnly 挂在 ValuePattern 上，不是元素本身的属性
            var hasValuePattern = TryGetValuePattern(focused, out var isValueReadOnly);
            if (hasValuePattern && isValueReadOnly)
            {
                reason = "焦点控件是只读的";
                return EditableTarget.NotEditable;
            }

            // ControlType 描述的是控件语义，并不保证“能否接收键盘文本”。
            // 豆包等 Chromium/CEF 输入区的焦点会报成 Group（中文“组”），
            // 网页 contenteditable、画布编辑器也可能报成 Custom/Pane。
            // 把这类“语义不标准”的控件当成不可编辑，会在 SendInput 之前就误拒。
            // 有可写 ValuePattern 时，即使类型是 Group/Custom，也可确认它可编辑；
            // 没有肯定证据时返回 Unknown，让注入逻辑按既有策略直接发送尝试。
            var controlType = current.ControlType;
            if (IsDefinitelyNonTextControl(controlType))
            {
                reason = $"焦点不是文本输入控件（ControlType={controlType.ProgrammaticName}）";
                return EditableTarget.NotEditable;
            }

            if (controlType == ControlType.Edit
                || controlType == ControlType.Document
                || hasValuePattern)
            {
                target = focused;
                reason = string.Empty;
                return EditableTarget.Editable;
            }

            target = null;
            reason = $"UIA 未提供可编辑语义（ControlType={controlType.ProgrammaticName}）";
            return EditableTarget.Unknown;
        }

        /// <summary>
        /// 读取 ValuePattern 及其只读状态。拿不到时返回 false：
        /// 不支持 ValuePattern 的控件（例如 Document）由 ControlType 分支继续判断，
        /// 无法读取也不等于只读。
        /// </summary>
        private static bool TryGetValuePattern(AutomationElement element, out bool isReadOnly)
        {
            isReadOnly = false;
            try
            {
                if (element.TryGetCurrentPattern(ValuePattern.Pattern, out var pattern))
                {
                    isReadOnly = ((ValuePattern)pattern).Current.IsReadOnly;
                    return true;
                }
            }
            catch (ElementNotAvailableException)
            {
                // 判定不了，交给调用方按“未知”处理
            }
            catch (COMException)
            {
                // 同上
            }
            catch (InvalidOperationException)
            {
                // 同上
            }

            return false;
        }

        /// <summary>
        /// 仅列出可以确定不会接收文本输入的标准控件类型。
        /// Group、Custom、Pane、ComboBox 等可能承载自定义编辑区，不能仅凭类型拒绝。
        /// </summary>
        private static bool IsDefinitelyNonTextControl(ControlType controlType)
        {
            return controlType == ControlType.Button
                || controlType == ControlType.CheckBox
                || controlType == ControlType.RadioButton
                || controlType == ControlType.MenuItem
                || controlType == ControlType.ListItem
                || controlType == ControlType.TreeItem
                || controlType == ControlType.TabItem
                || controlType == ControlType.Hyperlink
                || controlType == ControlType.Slider
                || controlType == ControlType.ScrollBar
                || controlType == ControlType.Thumb;
        }

        /// <summary>
        /// 逐字符发送 Unicode 按键事件，并尝试用 ValuePattern 读回校验。
        ///
        /// 校验结果**只用于如实报告，不作为回退判据**：很多控件（富文本、Document）
        /// 不回读 ValuePattern，若据此判失败再走剪贴板，会把同一段文字插两遍。
        /// 宁可漏报，也不要重复插入。
        /// </summary>
        private static bool TrySendInputVerified(string text, AutomationElement? target)
        {
            var before = TryReadValue(target);

            if (!SendUnicodeString(text))
            {
                WindowsDiagnostics.LogWarning("SendInput 发送失败（可能被 UIPI 拦截）");
                return false;
            }

            if (before is null)
            {
                return true;
            }

            for (var attempt = 0; attempt < 8; attempt++)
            {
                Thread.Sleep(25);
                var after = TryReadValue(target);
                if (after is not null && !string.Equals(after, before, StringComparison.Ordinal))
                {
                    return true;
                }
            }

            WindowsDiagnostics.LogWarning("SendInput 已发送，但读回校验未见变化（目标可能未接受）");
            return true;
        }

        private static string? TryReadValue(AutomationElement? element)
        {
            if (element is null)
            {
                return null;
            }

            try
            {
                if (element.TryGetCurrentPattern(ValuePattern.Pattern, out var pattern))
                {
                    return ((ValuePattern)pattern).Current.Value;
                }
            }
            catch (ElementNotAvailableException)
            {
                // 读不回来就算了，不影响上屏
            }
            catch (COMException)
            {
                // 同上
            }
            catch (InvalidOperationException)
            {
                // 同上
            }

            return null;
        }

        private static bool SendUnicodeString(string text)
        {
            foreach (var c in text)
            {
                if (!SendUnicodeChar(c))
                {
                    return false;
                }
            }

            return true;
        }

        private static bool SendUnicodeChar(char c)
        {
            var inputs = new INPUT[2];

            inputs[0] = new INPUT
            {
                type = INPUT_KEYBOARD,
                u = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = 0,
                        wScan = (ushort)c,
                        dwFlags = KEYEVENTF_UNICODE,
                        dwExtraInfo = GetMessageExtraInfo()
                    }
                }
            };

            inputs[1] = new INPUT
            {
                type = INPUT_KEYBOARD,
                u = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = 0,
                        wScan = (ushort)c,
                        dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                        dwExtraInfo = GetMessageExtraInfo()
                    }
                }
            };

            var sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
            return sent == inputs.Length;
        }

        private bool IsOurProcess(WindowsDiagnostics.ForegroundSnapshot snapshot)
        {
            return string.Equals(snapshot.ProcessName, _ourProcessName, StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>
        /// 最后的回退：把文本放进剪贴板再发 Ctrl+V。
        ///
        /// 两条必须守住的底线：
        /// 1. 完整保存/还原剪贴板的所有格式（只存纯文本会把用户的图片、文件永久毁掉）
        /// 2. 等目标真正消费完再还原，否则它会读到刚还原回去的旧内容
        /// 另外不再做「设置剪贴板失败也照发 Ctrl+V」——那等于把用户原有内容粘进文档。
        /// </summary>
        private static bool TryPasteWithClipboard(string text, WindowsDiagnostics.ForegroundSnapshot snapshot)
        {
            // 显式限定：本工程同时引了 WinForms，IDataObject 在两边都有
            System.Windows.IDataObject? original = null;

            try
            {
                try
                {
                    original = System.Windows.Clipboard.GetDataObject();
                }
                catch
                {
                    // 拿不到原始剪贴板就只能放弃还原，但仍继续注入
                }

                System.Windows.Clipboard.SetText(text);
                Thread.Sleep(30);

                var inputs = new[]
                {
                    CreateVirtualKeyInput(VK_CONTROL, 0),
                    CreateVirtualKeyInput((ushort)'V', 0),
                    CreateVirtualKeyInput((ushort)'V', KEYEVENTF_KEYUP),
                    CreateVirtualKeyInput(VK_CONTROL, KEYEVENTF_KEYUP)
                };

                var sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
                if (sent != inputs.Length)
                {
                    WindowsDiagnostics.LogWarning($"剪贴板粘贴失败: Ctrl+V 未能发出（{snapshot.ProcessName}）");
                    return false;
                }

                Thread.Sleep(ClipboardConsumeDelayMs);
                return true;
            }
            catch (Exception ex)
            {
                WindowsDiagnostics.LogWarning($"剪贴板粘贴失败: {snapshot.ProcessName} | {ex.Message}");
                return false;
            }
            finally
            {
                try
                {
                    if (original is not null)
                    {
                        System.Windows.Clipboard.SetDataObject((object)original, true);
                    }
                    else
                    {
                        System.Windows.Clipboard.Clear();
                    }
                }
                catch
                {
                    // 还原失败不致命，但不能因此中断注入流程
                }
            }
        }

        private void LogInjectionSnapshot(WindowsDiagnostics.ForegroundSnapshot? snapshot, int length)
        {
            if (snapshot is null)
            {
                WindowsDiagnostics.LogInfo($"注入前快照: len={length}, foreground=<none>, admin={WindowsDiagnostics.IsElevated()}");
                return;
            }

            var title = string.IsNullOrWhiteSpace(snapshot.WindowTitle) ? "<empty>" : snapshot.WindowTitle;
            var role = string.IsNullOrWhiteSpace(snapshot.FocusedRole) ? "unknown" : snapshot.FocusedRole;
            WindowsDiagnostics.LogInfo(
                $"注入前快照: len={length}, app={snapshot.ProcessName}, pid={snapshot.ProcessId}, hwnd=0x{snapshot.Hwnd.ToInt64():X}, role={role}, title={title}, self={IsOurProcess(snapshot)}, admin={WindowsDiagnostics.IsElevated()}");
        }

        #region Win32 API

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        private static extern nint GetMessageExtraInfo();

        private const int INPUT_KEYBOARD = 1;
        private const uint KEYEVENTF_UNICODE = 0x0004;
        private const uint KEYEVENTF_KEYUP = 0x0002;
        private const ushort VK_CONTROL = 0x11;

        private static INPUT CreateVirtualKeyInput(ushort virtualKey, uint flags)
        {
            return new INPUT
            {
                type = INPUT_KEYBOARD,
                u = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = virtualKey,
                        wScan = 0,
                        dwFlags = flags,
                        dwExtraInfo = GetMessageExtraInfo()
                    }
                }
            };
        }

        [StructLayout(LayoutKind.Sequential)]
        struct INPUT
        {
            public int type;
            public InputUnion u;
        }

        /// <summary>
        /// 联合体必须和**最大的成员**（MOUSEINPUT）一样大。
        ///
        /// 只放 KEYBDINPUT 的话整个 INPUT 只有 32 字节，而 Windows x64 上原生
        /// <c>sizeof(INPUT)</c> 是 40 —— cbSize 不对时 SendInput 一律返回 0
        /// （ERROR_INVALID_PARAMETER），一个字符都发不出去，而且不报错。
        ///
        /// 这个坑一直藏着：旧代码在 SendInput 失败后会回退到
        /// <c>Forms.SendKeys.SendWait("^v")</c>，那是 WinForms 内部正确的结构，
        /// 所以一直是它在干活，掩盖了这里的错误。
        /// </summary>
        [StructLayout(LayoutKind.Explicit)]
        struct InputUnion
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public nint dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public nint dwExtraInfo;
        }

        #endregion
    }
}
