using System.ComponentModel;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using TextSync.Core;
using System.Collections.ObjectModel;
using System.Windows.Threading;
using System.Text;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;

namespace TextSync.Host
{
    public partial class MainWindow : Window
    {
        private const int MaxDiagnosticEntries = 8;

        /// <summary>引擎与 mDNS 在改端口时要重建，所以不是 readonly。</summary>
        private TextSyncServerEngine _engine = null!;
        private IMdnsService _mdnsService = null!;

        private readonly ITextInjector _injector = new WindowsTextInjector();
        private readonly FloatingPillWindow _overlay;
        private readonly DispatcherTimer _diagTimer;
        private readonly Queue<string> _diagnosticEntries = new();
        private string? _lastAction;
        private int _currentPort = SettingsStore.DefaultPort;

        /// <summary>托盘图标。窗口关掉/最小化都只是隐藏，真正退出靠它或底栏「退出应用」。</summary>
        private Forms.NotifyIcon? _tray;

        /// <summary>真正的退出流程（Application.Shutdown），用来放行 OnClosing 的"收进托盘"。</summary>
        private bool _quitting;

        /// <summary>第一次收到托盘时提示一次，之后不再打扰。</summary>
        private bool _trayHintShown;

        public ObservableCollection<string> History { get; } = new();

        public MainWindow()
        {
            InitializeComponent();
            SetupTrayIcon();

            // 注销/关机时不能让 OnClosing 把窗口藏起来挡路
            System.Windows.Application.Current.SessionEnding += (_, _) => _quitting = true;

            HistoryList.ItemsSource = History;
            DiagnosticsLog.Text = "初始化诊断中...";
            // 诊断与日志由设置里的开关控制，默认关（只在排查问题时才需要看），选择会记住
            SetDiagnosticsVisible(SettingsStore.LoadShowDiagnostics(), persist: false);
            UpdateEmptyHistoryHint();

            // 开机启动以注册表为准，不额外存一份到 settings.json。
            // 老版本登记的命令里没有 --background，升级后补上，否则登录自启还会弹主窗口。
            StartupRegistration.EnsureBackgroundArgument();
            StartupToggle.IsChecked = StartupRegistration.IsEnabled();

            _overlay = new FloatingPillWindow();
            // 悬浮条的自检信息走同一条「诊断与日志」：主窗口有字、屏幕底部没字时，
            // 这里能直接看到它选的是哪块屏、窗口摆在了哪个像素位置。
            _overlay.DiagnosticChanged += message => Dispatcher.Invoke(() =>
            {
                AppendDiagnosticEntry($"悬浮条: {message}");
                RefreshDiagnostics(_lastAction);
            });
            _overlay.Show();

            // 诊断信息定时刷新 (每秒一次)
            _diagTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _diagTimer.Tick += (s, e) => RefreshDiagnostics();
            _diagTimer.Start();

            StartServer(SettingsStore.LoadPort());

            _lastAction = "服务启动成功";
            AppendDiagnosticEntry("应用启动");
            RefreshDiagnostics(_lastAction);
        }

        /// <summary>按指定端口启动引擎与 mDNS 广播（供启动和改端口时调用）。</summary>
        private void StartServer(int port)
        {
            _engine = new TextSyncServerEngine(port, _injector);
            WireEngineEvents(_engine);
            _engine.Start();

            _mdnsService = MdnsServiceFactory.Create(port);
            _mdnsService.Start();

            _currentPort = port;
            PortBox.Text = port.ToString();
            UpdateIpPill(port);
        }

        /// <summary>
        /// 在顶栏显示「本机 LAN IP:端口」。
        ///
        /// 手机端手动连接时要填的是**这个**地址，而不是日志里那个 0.0.0.0
        /// （0.0.0.0 只是「监听所有网卡」，填了连不上）。
        /// </summary>
        private void UpdateIpPill(int port)
        {
            var ip = GetLocalIPv4();
            if (string.IsNullOrEmpty(ip))
            {
                IpPill.Visibility = Visibility.Collapsed;
                return;
            }

            IpText.Text = $"{ip}:{port}";
            IpPill.Visibility = Visibility.Visible;
        }

        /// <summary>
        /// 取本机第一个能用的 IPv4。
        /// 跳过回环、APIPA(169.254.x.x) 和常见虚拟网卡 —— 那些地址手机连不上，
        /// 显示出来反而误导（macOS 那边就因为多网卡踩过坑）。
        /// </summary>
        private static string GetLocalIPv4()
        {
            string[] virtualHints =
            {
                "virtual", "vmware", "virtualbox", "hyper-v", "vethernet",
                "tailscale", "zerotier", "wsl", "loopback", "docker", "vpn", "tap", "tun"
            };

            try
            {
                foreach (var ni in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up)
                    {
                        continue;
                    }

                    if (ni.NetworkInterfaceType == System.Net.NetworkInformation.NetworkInterfaceType.Loopback)
                    {
                        continue;
                    }

                    var label = $"{ni.Name} {ni.Description}".ToLowerInvariant();
                    if (virtualHints.Any(label.Contains))
                    {
                        continue;
                    }

                    foreach (var addr in ni.GetIPProperties().UnicastAddresses)
                    {
                        if (addr.Address.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork)
                        {
                            continue;
                        }

                        var ip = addr.Address.ToString();
                        if (ip.StartsWith("169.254."))
                        {
                            continue; // APIPA：没拿到 DHCP，不可用
                        }

                        return ip;
                    }
                }
            }
            catch (Exception ex)
            {
                WindowsDiagnostics.LogWarning($"获取本机 IP 失败: {ex.Message}");
            }

            return string.Empty;
        }

        /// <summary>
        /// 事件绑定单独抽出来：改端口会重建引擎，必须能重新绑一次。
        /// </summary>
        private void WireEngineEvents(TextSyncServerEngine engine)
        {
            engine.StatusChanged += msg => Dispatcher.Invoke(() => {
                StatusText.Text = msg;
                var connected = msg.Contains("已连接");
                StatusDot.Fill = (System.Windows.Media.Brush)FindResource(connected ? "SuccessBrush" : "IdleBrush");
                // 波纹只在等待连接时出现
                StatusPulse.Visibility = connected ? Visibility.Collapsed : Visibility.Visible;
                RefreshDiagnostics();
            });

            engine.RealTimeTextChanged += text => Dispatcher.Invoke(() => {
                PreviewText.Text = string.IsNullOrEmpty(text) ? "等待语音输入…" : text;
                PreviewText.Foreground = (System.Windows.Media.Brush)FindResource(string.IsNullOrEmpty(text) ? "TextTertiaryBrush" : "TextPrimaryBrush");
                // 有实时文字时描边换成强调色：一眼知道「现在正在进字」（Mac 是预览卡玻璃带淡强调色）
                PreviewCard.BorderBrush = (System.Windows.Media.Brush)FindResource(string.IsNullOrEmpty(text) ? "CardBorderBrush" : "AccentBrush");
                _overlay.UpdateText(text);
            });

            engine.HistoryAdded += text => Dispatcher.Invoke(() => {
                History.Insert(0, text);
                if (History.Count > 20) History.RemoveAt(20);
                UpdateEmptyHistoryHint();
                _lastAction = "收到并同步一条文本";
                RefreshDiagnostics();
            });

            engine.DiagnosticLogged += msg => Dispatcher.Invoke(() => {
                _lastAction = StripTimestamp(msg);
                AppendDiagnosticEntry(msg);
                RefreshDiagnostics(_lastAction);
            });
        }

        // MARK: - 设置

        /// <summary>空状态提示跟历史列表互斥（Mac 上也有这块）。</summary>
        private void UpdateEmptyHistoryHint()
        {
            EmptyHistoryHint.Visibility = History.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        /// <summary>设置里的「诊断与日志」开关：打开就直接显示日志段，选择会记住。</summary>
        private void DiagnosticsToggle_Click(object sender, RoutedEventArgs e)
        {
            SetDiagnosticsVisible(DiagnosticsToggle.IsChecked == true, persist: true);
        }

        private void SetDiagnosticsVisible(bool visible, bool persist)
        {
            DiagnosticsSection.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            DiagnosticsToggle.IsChecked = visible;

            if (persist)
            {
                SettingsStore.SaveShowDiagnostics(visible);
            }
        }

        private void Settings_Click(object sender, RoutedEventArgs e)
        {
            PortBox.Text = _currentPort.ToString();
            PortError.Text = string.Empty;
            // 注册表可能被别处改过（任务管理器的「启动」页、其它工具），每次打开都回读一次
            StartupToggle.IsChecked = StartupRegistration.IsEnabled();
            StartupError.Text = string.Empty;
            SettingsPopup.IsOpen = true;
        }

        /// <summary>开关「开机自动启动」：改的是 HKCU 的 Run 键，不需要管理员权限。</summary>
        private void StartupToggle_Click(object sender, RoutedEventArgs e)
        {
            var enabled = StartupToggle.IsChecked == true;
            var error = StartupRegistration.Set(enabled);
            StartupError.Text = error ?? string.Empty;

            if (error is not null)
            {
                // 写失败就回读真实状态，别让勾选框跟注册表不一致
                StartupToggle.IsChecked = StartupRegistration.IsEnabled();
            }
        }

        private void ApplyPort_Click(object sender, RoutedEventArgs e)
        {
            var text = PortBox.Text.Trim();
            if (!int.TryParse(text, out var port))
            {
                PortError.Text = "请输入数字端口";
                return;
            }

            if (!SettingsStore.IsValid(port))
            {
                PortError.Text = $"端口需在 {SettingsStore.MinPort}–{SettingsStore.MaxPort} 之间";
                return;
            }

            if (port == _currentPort)
            {
                SettingsPopup.IsOpen = false;
                return;
            }

            if (!IsPortAvailable(port))
            {
                PortError.Text = $"端口 {port} 已被占用，换一个";
                return;
            }

            RestartServer(port);
        }

        /// <summary>
        /// 换端口：停掉旧引擎与广播 → 存设置 → 用新端口重建。
        /// 已连上的手机会断开，但它们处于退避重连中，mDNS 重新广播后会带着新端口被发现。
        /// </summary>
        private void RestartServer(int port)
        {
            try
            {
                _engine.Dispose();
            }
            catch (Exception ex)
            {
                WindowsDiagnostics.LogWarning($"停止旧服务失败: {ex.Message}");
            }

            try
            {
                _mdnsService.Stop();
            }
            catch (Exception ex)
            {
                WindowsDiagnostics.LogWarning($"停止旧广播失败: {ex.Message}");
            }

            SettingsStore.SavePort(port);
            StartServer(port);

            SettingsPopup.IsOpen = false;
            PortError.Text = string.Empty;

            _lastAction = $"服务端口已改为 {port}";
            AppendDiagnosticEntry(_lastAction);
            RefreshDiagnostics(_lastAction);
        }

        /// <summary>
        /// 同步探一下端口能不能绑。引擎的 <c>TcpListener.Start()</c> 在端口被占用时会直接抛，
        /// 先探一次能给出更友好的提示，而不是让异常冒到 UI 线程。
        /// </summary>
        private static bool IsPortAvailable(int port)
        {
            System.Net.Sockets.TcpListener? probe = null;
            try
            {
                probe = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Any, port);
                probe.Start();
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                try
                {
                    probe?.Stop();
                }
                catch
                {
                    // 忽略探测用的清理失败
                }
            }
        }

        private void RefreshDiagnostics(string? lastAction = null)
        {
            try
            {
                var lines = WindowsDiagnostics.BuildDiagnosticsLines(lastAction ?? _lastAction).ToList();

                if (_diagnosticEntries.Count > 0)
                {
                    lines.Add("Recent logs:");
                    lines.AddRange(_diagnosticEntries);
                }

                if (lines.Count == 0)
                {
                    lines.Add("No diagnostics available.");
                }

                DiagnosticsLog.Text = string.Join(Environment.NewLine, lines);
            }
            catch (Exception ex)
            {
                DiagnosticsLog.Text =
                    "Diagnostics render failed." + Environment.NewLine +
                    ex.GetType().Name + ": " + ex.Message;
            }
        }

        private void HistoryItem_MouseDown(object sender, MouseButtonEventArgs e)
        {
            if (sender is FrameworkElement fe && fe.DataContext is string text)
            {
                // 复制到剪贴板
                System.Windows.Clipboard.SetText(text);
                ShowCopiedMark(fe);
                
                _lastAction = "已复制到剪贴板";
                AppendDiagnosticEntry($"已复制到剪贴板: {text.Length} 字");
                RefreshDiagnostics(_lastAction);
            }
        }

        /// <summary>复制成功后把条目左侧的复制图标换成绿色的勾，1.4 秒后换回（跟 Mac 一致）。</summary>
        private void ShowCopiedMark(FrameworkElement item)
        {
            if (item is not System.Windows.Controls.Border { Child: System.Windows.Controls.DockPanel panel } ||
                panel.Children.Count == 0 ||
                panel.Children[0] is not System.Windows.Controls.TextBlock icon)
            {
                return;
            }

            icon.Text = "\uE73E";
            icon.Foreground = (System.Windows.Media.Brush)FindResource("SuccessBrush");

            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.4) };
            timer.Tick += (_, _) =>
            {
                timer.Stop();
                icon.Text = "\uE8C8";
                icon.Foreground = (System.Windows.Media.Brush)FindResource("AccentBrush");
            };
            timer.Start();
        }

        private void Quit_Click(object sender, RoutedEventArgs e)
        {
            QuitApp();
        }

        // MARK: - 托盘

        private void SetupTrayIcon()
        {
            var menu = new Forms.ContextMenuStrip();
            menu.Items.Add("显示窗口", null, (_, _) => RestoreFromTray());
            menu.Items.Add(new Forms.ToolStripSeparator());
            menu.Items.Add("退出应用", null, (_, _) => QuitApp());

            Drawing.Icon? icon = null;
            try
            {
                var exe = Environment.ProcessPath;
                if (!string.IsNullOrEmpty(exe))
                {
                    icon = Drawing.Icon.ExtractAssociatedIcon(exe);
                }
            }
            catch
            {
                // 读不到 app 图标就用系统图标兜底，不影响功能
            }

            _tray = new Forms.NotifyIcon
            {
                Icon = icon ?? Drawing.SystemIcons.Application,
                Text = "TextSync Server",
                Visible = true,
                ContextMenuStrip = menu,
            };
            _tray.DoubleClick += (_, _) => RestoreFromTray();
        }

        /// <summary>把窗口藏进托盘（引擎继续跑），并给第一次操作一个提示。</summary>
        private void HideToTray()
        {
            // 托盘图标没建起来时退化成普通最小化，至少还能从任务栏找回来
            if (_tray is null)
            {
                WindowState = WindowState.Minimized;
                return;
            }

            // 设置弹层是独立窗口，主窗藏起来后它不会自己关，先收掉
            SettingsPopup.IsOpen = false;
            Hide();

            if (_trayHintShown)
            {
                return;
            }

            _trayHintShown = true;
            try
            {
                _tray.ShowBalloonTip(2500,
                    "TextSync 仍在运行",
                    "窗口已收到托盘，双击托盘图标可以重新打开。",
                    Forms.ToolTipIcon.Info);
            }
            catch
            {
                // 通知中心被关掉时忽略
            }
        }

        private void RestoreFromTray()
        {
            WindowState = WindowState.Normal;
            Show();
            Activate();
        }

        /// <summary>真正退出：先收掉托盘图标，再让 WPF 关窗（OnClosed 负责停服务）。</summary>
        private void QuitApp()
        {
            if (_quitting)
            {
                return;
            }

            _quitting = true;
            if (_tray is not null)
            {
                _tray.Visible = false;
                _tray.Dispose();
                _tray = null;
            }

            System.Windows.Application.Current.Shutdown();
        }

        protected override void OnClosing(CancelEventArgs e)
        {
            // 标题栏 × / Alt+F4 / 任务栏关闭：一律收进托盘，不退出。
            // 真正退出时 _quitting 已置位，这里放行。
            if (!_quitting)
            {
                e.Cancel = true;
                HideToTray();
            }

            base.OnClosing(e);
        }

        protected override void OnClosed(EventArgs e)
        {
            _diagTimer.Stop();
            _mdnsService.Stop();
            _engine.Dispose();
            _overlay.Close();

            _tray?.Dispose();
            _tray = null;

            AppendDiagnosticEntry("应用退出");
            base.OnClosed(e);
        }

        private void AppendDiagnosticEntry(string message)
        {
            if (string.IsNullOrWhiteSpace(message))
            {
                return;
            }

            while (_diagnosticEntries.Count >= MaxDiagnosticEntries)
            {
                _diagnosticEntries.Dequeue();
            }

            _diagnosticEntries.Enqueue(message);
            WindowsDiagnostics.LogInfo(message);
        }

        private static string StripTimestamp(string message)
        {
            var separatorIndex = message.IndexOf(" - ", StringComparison.Ordinal);
            return separatorIndex >= 0 ? message[(separatorIndex + 3)..] : message;
        }
    }
}
