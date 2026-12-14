using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Forms = System.Windows.Forms;

namespace TextSync.Host
{
    /// <summary>
    /// 屏幕底部的「待上屏」实时文字条：一层贴底的透明置顶窗口 + 里面居中的深色胶囊。
    ///
    /// 定位**全部走物理像素**（`GetWindowRect` 量、`SetWindowPos` 摆）：WPF 的 `Left`
    /// /`Top`/`Width` 是 DIP，跟 `Screen.Bounds` 的像素混着算，只要缩放不是 100% 就会错开，
    /// 一旦算错整条窗口就落到屏幕外面 —— 表现就是「主窗口有字、底部什么都没有」。
    /// 高度仍由内容决定（XAML 里 `SizeToContent="Height"`），所以每次尺寸变化都要重新贴底。
    /// </summary>
    public partial class FloatingPillWindow : Window
    {
        /// <summary>上一帧胶囊是否正在显示，用来识别「一段新的语音开始」。</summary>
        private bool _isShowing;

        /// <summary>胶囊现在贴在哪块屏上（每段语音开始时重选，中途不跳屏）。</summary>
        private Forms.Screen? _targetScreen;

        /// <summary>
        /// 自检信息（选屏、窗口矩形、可见性、扩展样式）。主窗口的「诊断与日志」直接显示，
        /// 也落盘到 %LOCALAPPDATA%\TextSync\Logs。没有 Windows 机器可复现时，这些是唯一线索。
        /// </summary>
        public event Action<string>? DiagnosticChanged;

        public FloatingPillWindow()
        {
            InitializeComponent();

            // 高度交给内容：文字有几行，窗口就多高（XAML 里 `SizeToContent="Height"`）。
            // 所以每次尺寸变化都要把底边重新钉回屏幕底边，否则底边会跟着往上跑。
            SizeChanged += (_, _) => PinToBottom(topmost: false);

            // 跨屏拖动/缩放变化时 WPF 会自己改窗口尺寸，位置得跟着重算
            DpiChanged += (_, _) => PinToBottom(topmost: false);

            // 窗口句柄到 SourceInitialized 才存在。在那里先定一次位，早于窗口真正显示，
            // 所以不会先闪在错误的屏幕上。
            SourceInitialized += (_, _) =>
            {
                ApplyOverlayStyles();
                PositionOnTargetScreen();
            };

            // Loaded 时再补一次：窗口真正显示、外壳样式落定之后再确认工具窗口位与置顶
            Loaded += (_, _) =>
            {
                ApplyOverlayStyles();
                PinToBottom(topmost: true);
                ReportGeometry("窗口已加载");
            };

            // 换分辨率 / 插拔显示器 / 改缩放：底边按新几何重新钉一次
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;
        }

        public void UpdateText(string text)
        {
            // 悬浮条只是提示层，任何异常都不能连累上屏主链路：就地记日志、静默放弃这一帧
            try
            {
                if (string.IsNullOrEmpty(text))
                {
                    _isShowing = false;
                    // 阴影层必须一起隐藏：它自带近黑的底色，只藏内容层会在屏幕底部留一条黑带。
                    // 用 Collapsed 而不是 Hidden：Hidden 仍占布局高度，窗口收不小。
                    PillShadow.Visibility = Visibility.Collapsed;
                    PillBorder.Visibility = Visibility.Collapsed;
                    return;
                }

                // 万一窗口被谁藏了（或第一次 Show 没成），补一次；已显示时 Show 是空操作
                if (!IsVisible)
                {
                    Show();
                    ApplyOverlayStyles();
                }

                // 只在一段新的语音开始时重新选屏：胶囊已经显示时不要中途跳屏，
                // 否则用户正在读的字会从一块屏跳到另一块。
                if (!_isShowing)
                {
                    PositionOnTargetScreen();
                    _isShowing = true;
                }

                OverlayText.Text = text;
                PillShadow.Visibility = Visibility.Visible;
                PillBorder.Visibility = Visibility.Visible;

                // 窗口高度是 SizeToContent 跟着文字走的。先强制排一次版让新高度立刻生效，
                // 再按屏幕底边把窗口重新钉住 —— 否则可能先按旧高度显示一帧、字被顶掉。
                UpdateLayout();
                // 重新抬一次置顶：别的程序（尤其是全屏 / 自己也是置顶的）会把这条压到后面，
                // 只在启动时置顶一次，后面就再也不会自己浮上来。
                PinToBottom(topmost: true);
            }
            catch (Exception ex)
            {
                Report($"更新失败: {ex.GetType().Name}: {ex.Message}");
            }
        }

        /// <summary>
        /// 把胶囊搬到「输入框当前所在那块屏幕」的底部，并按整屏宽收窄可用宽度。
        /// 宽度仍是整屏宽（文字超过「屏宽 − 两侧 48」才换行），高度不在这里写死：
        /// 由内容决定，<see cref="PinToBottom"/> 负责贴底。
        /// </summary>
        public void PositionOnTargetScreen()
        {
            var screen = ResolveTargetScreen();
            if (screen is null)
            {
                return;
            }

            _targetScreen = screen;

            // 屏幕给的是物理像素；WPF 的 Width/MaxHeight 是 DIP，按当前窗口的缩放换算。
            // 算出来的宽度只影响「文字多少换行」，最终位置由 PinToBottom 用像素钉死，
            // 所以缩放换算不精确也不会把窗口送出屏幕。
            var scale = VisualTreeHelper.GetDpi(this);
            var scaleX = scale.DpiScaleX > 0 ? scale.DpiScaleX : 1.0;
            var scaleY = scale.DpiScaleY > 0 ? scale.DpiScaleY : 1.0;

            Width = screen.Bounds.Width / scaleX;
            // 文字再长也不让窗口顶出屏幕（真长到超过整屏，超出部分只能被系统裁掉）
            MaxHeight = screen.Bounds.Height / scaleY;

            UpdateLayout();
            PinToBottom(topmost: true);
            ReportGeometry("开始一段新的语音");
        }

        /// <summary>
        /// 保持窗口底边贴住目标屏幕的底边。全部用物理像素：
        /// 先用 <see cref="GetWindowRect"/> 量出窗口真实像素尺寸（WPF 已经把 DIP 高度换算好了），
        /// 再 <see cref="SetWindowPos"/> 摆到「屏幕底边 − 窗口高度」，水平居中。
        /// </summary>
        private void PinToBottom(bool topmost)
        {
            var handle = new WindowInteropHelper(this).Handle;
            if (handle == IntPtr.Zero)
            {
                return;
            }

            var screen = _targetScreen ?? ResolveTargetScreen();
            if (screen is null)
            {
                return;
            }

            if (!GetWindowRect(handle, out var rect))
            {
                return;
            }

            var width = rect.Right - rect.Left;
            var height = rect.Bottom - rect.Top;
            // 第一次布局前窗口还没有真实尺寸；等 SizeChanged 再来钉。
            if (width <= 0 || height <= 0)
            {
                return;
            }

            var area = screen.Bounds; // 物理像素
            var x = area.Left + (area.Width - width) / 2;
            var y = area.Bottom - height;
            if (y < area.Top)
            {
                // 窗口比整个屏还高：贴住顶部，宁可下半截贴到屏幕底边之外也不要把字顶出去
                y = area.Top;
            }

            var insertAfter = topmost ? HWND_TOPMOST : IntPtr.Zero;
            var flags = SWP_NOSIZE | SWP_NOACTIVATE | (topmost ? 0u : SWP_NOZORDER);
            SetWindowPos(handle, insertAfter, x, y, 0, 0, flags);
        }

        private void OnDisplaySettingsChanged(object? sender, EventArgs e)
        {
            // SystemEvents 在自己的线程上抛事件，动窗口必须回到 UI 线程
            Dispatcher.BeginInvoke(new Action(() =>
            {
                _targetScreen = null;
                if (_isShowing)
                {
                    PositionOnTargetScreen();
                }
            }));
        }

        /// <summary>
        /// 透明悬浮层的外壳样式：
        /// - `WS_EX_TOOLWINDOW` + 去掉 `WS_EX_APPWINDOW`：**`ShowInTaskbar="False"` 挡不住
        ///   Alt+Tab**（WPF 只是去掉 APPWINDOW 并挂一个隐藏 owner），要显式给工具窗口位，
        ///   否则切窗口时会多出一个看不见的 TextSync。
        /// - `WS_EX_TRANSPARENT`：整条窗口不接鼠标（跟 Mac 的 `ignoresMouseEvents = true` 对齐），
        ///   胶囊只是提示，点在字上也不该被它吃掉。
        /// </summary>
        private void ApplyOverlayStyles()
        {
            var handle = new WindowInteropHelper(this).Handle;
            if (handle == IntPtr.Zero)
            {
                return;
            }

            var exStyle = GetWindowLongPtr(handle, GWL_EXSTYLE).ToInt64();
            exStyle |= WS_EX_TOOLWINDOW;
            exStyle |= WS_EX_TRANSPARENT;
            exStyle &= ~WS_EX_APPWINDOW;
            SetWindowLongPtr(handle, GWL_EXSTYLE, new IntPtr(exStyle));

            // 改扩展样式后让系统重新算一遍窗口外观（TOOLWINDOW 会改变窗口的归属/列表行为）
            SetWindowPos(handle, IntPtr.Zero, 0, 0, 0, 0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }

        /// <summary>
        /// 优先使用前台窗口所在屏幕。选屏发生在 UI 线程，不能同步调用其他应用的
        /// UI Automation 提供程序，否则目标应用响应慢会阻塞悬浮条显示。
        /// </summary>
        private static Forms.Screen? ResolveTargetScreen()
        {
            var foreground = GetForegroundWindow();
            if (foreground != IntPtr.Zero)
            {
                try
                {
                    var screen = Forms.Screen.FromHandle(foreground);
                    if (screen is not null)
                    {
                        return screen;
                    }
                }
                catch (ArgumentException)
                {
                    // 句柄无效，往下退化
                }
            }

            return Forms.Screen.FromPoint(Forms.Cursor.Position) ?? Forms.Screen.PrimaryScreen;
        }

        /// <summary>把悬浮条此刻的真实状态写进诊断（选屏、像素矩形、可见性、扩展样式）。</summary>
        private void ReportGeometry(string stage)
        {
            try
            {
                var handle = new WindowInteropHelper(this).Handle;
                var screen = _targetScreen ?? ResolveTargetScreen();
                var area = screen?.Bounds ?? new System.Drawing.Rectangle();

                var window = "无句柄";
                if (handle != IntPtr.Zero && GetWindowRect(handle, out var rect))
                {
                    var style = GetWindowLongPtr(handle, GWL_EXSTYLE).ToInt64();
                    window = $"窗口 {rect.Left},{rect.Top} {rect.Right - rect.Left}×{rect.Bottom - rect.Top}px " +
                             $"可见={(IsWindowVisible(handle) ? "是" : "否")} " +
                             $"置顶={((style & WS_EX_TOPMOST) != 0 ? "是" : "否")} " +
                             $"样式=0x{style:X}";
                }

                var dpi = VisualTreeHelper.GetDpi(this);
                Report($"{stage}：屏 {screen?.DeviceName ?? "?"} " +
                       $"{area.Left},{area.Top} {area.Width}×{area.Height}px，{window}，" +
                       $"DPI={dpi.DpiScaleX:0.##}/{dpi.DpiScaleY:0.##}，文字 {OverlayText.Text.Length} 字");
            }
            catch (Exception ex)
            {
                Report($"读取状态失败: {ex.GetType().Name}: {ex.Message}");
            }
        }

        private void Report(string message) => DiagnosticChanged?.Invoke(message);

        protected override void OnClosed(EventArgs e)
        {
            // 静态事件会一直握着这个窗口，退出前必须摘掉
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
            base.OnClosed(e);
        }

        private const int GWL_EXSTYLE = -20;
        private const long WS_EX_TOPMOST = 0x00000008L;
        private const long WS_EX_TRANSPARENT = 0x00000020L;
        private const long WS_EX_TOOLWINDOW = 0x00000080L;
        private const long WS_EX_APPWINDOW = 0x00040000L;

        private static readonly IntPtr HWND_TOPMOST = new(-1);

        private const uint SWP_NOSIZE = 0x0001;
        private const uint SWP_NOMOVE = 0x0002;
        private const uint SWP_NOZORDER = 0x0004;
        private const uint SWP_NOACTIVATE = 0x0010;
        private const uint SWP_FRAMECHANGED = 0x0020;

        [StructLayout(LayoutKind.Sequential)]
        private struct RECT
        {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
        private static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
        private static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

        [DllImport("user32.dll")]
        private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter,
            int x, int y, int cx, int cy, uint uFlags);

        [DllImport("user32.dll")]
        private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();
    }
}
