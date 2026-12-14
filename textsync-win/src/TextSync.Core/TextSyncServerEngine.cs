using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace TextSync.Core
{
    public class TextSyncServerEngine : IDisposable
    {
        private readonly int _port;
        private readonly ITextInjector _textInjector;
        private TcpListener? _listener;
        private bool _isRunning;
        private readonly List<ConnectedClient> _clients = new();

        public event Action<string>? RealTimeTextChanged;
        public event Action<string>? StatusChanged;
        public event Action<string>? HistoryAdded;
        public event Action<string>? DiagnosticLogged;

        public TextSyncServerEngine(int port, ITextInjector textInjector)
        {
            _port = port;
            _textInjector = textInjector;
        }

        public void Start()
        {
            if (_isRunning)
            {
                LogDiagnostic($"服务已在端口 {_port} 运行");
                return;
            }

            _isRunning = true;
            _listener = new TcpListener(IPAddress.Any, _port);
            _listener.Start();
            StatusChanged?.Invoke("服务已启动，等待连接...");
            // 别写 0.0.0.0：它只是「监听所有网卡」，不是能填给手机用的地址，
            // 显示出来会被误当成本机 IP。真实 LAN IP 由界面层负责展示。
            LogDiagnostic($"服务监听已启动: 端口 {_port}（所有网卡）");

            Task.Run(AcceptClientsAsync);
        }

        public void Stop()
        {
            if (!_isRunning)
            {
                return;
            }

            _isRunning = false;

            try
            {
                _listener?.Stop();
            }
            catch
            {
                // Ignore listener shutdown errors during app exit.
            }

            _listener = null;
            StatusChanged?.Invoke("服务已停止");
            LogDiagnostic("服务已停止");
        }

        private async Task AcceptClientsAsync()
        {
            while (_isRunning && _listener != null)
            {
                try
                {
                    var client = await _listener.AcceptTcpClientAsync();
                    _ = HandleClientAsync(client);
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch (Exception ex)
                {
                    LogDiagnostic($"监听异常: {ex.Message}");
                    break;
                }
            }
        }

        private async Task HandleClientAsync(TcpClient tcpClient)
        {
            using var client = new ConnectedClient(tcpClient);
            lock (_clients) _clients.Add(client);
            
            UpdateStatus();
            LogDiagnostic($"新连接: {tcpClient.Client.RemoteEndPoint}");

            var reader = new StreamReader(client.Stream, Encoding.UTF8);
            var writer = new StreamWriter(client.Stream, Encoding.UTF8) { AutoFlush = true };

            // Send Hello
            await writer.WriteLineAsync(JsonSerializer.Serialize(ServerMessage.Hello(Environment.MachineName)));
            LogDiagnostic($"已发送握手到 {tcpClient.Client.RemoteEndPoint}");

            try
            {
                while (_isRunning)
                {
                    var line = await reader.ReadLineAsync();
                    if (line == null) break;

                    var message = JsonSerializer.Deserialize<ClientMessage>(line);
                    if (message == null) continue;

                    switch (message.Type)
                    {
                        case "connect":
                            if (message.DeviceInfo != null)
                            {
                                client.DeviceInfo = message.DeviceInfo;
                                // 精简格式：设备名 (系统 版本)
                                client.Description = $"{message.DeviceInfo.Name} ({message.DeviceInfo.Platform} {message.DeviceInfo.Version})";
                                UpdateStatus();
                                LogDiagnostic($"设备已注册: {client.Description}");
                                await writer.WriteLineAsync(JsonSerializer.Serialize(ServerMessage.Ack()));
                            }
                            break;

                        case "draft":
                            RealTimeTextChanged?.Invoke(message.Text ?? "");
                            break;

                        case "segment":
                        {
                            // 手机输入法把一段 marked text 落定后发来：只注入新增的 delta。
                            // 不结束整句、不记历史；commit 仍然负责收尾。
                            var text = message.Text ?? string.Empty;
                            if (text.Length > client.InjectedText.Length
                                && text.StartsWith(client.InjectedText, StringComparison.Ordinal))
                            {
                                var delta = text.Substring(client.InjectedText.Length);
                                if (!string.IsNullOrEmpty(delta))
                                {
                                    var ok = _textInjector.InjectText(delta);
                                    // 只有真的注入成功才推进前缀；失败时下一次 segment/commit
                                    // 会从旧前缀重算，把这段补回来。
                                    if (ok)
                                    {
                                        client.InjectedText = text;
                                    }
                                    LogDiagnostic(ok
                                        ? $"分段注入: {delta.Length} 字"
                                        : $"分段注入失败: {delta.Length} 字");
                                }
                            }
                            else
                            {
                                LogDiagnostic(
                                    $"忽略分段: 不是已注入前缀的延长（已注入 {client.InjectedText.Length} 字，收到 {text.Length} 字）");
                            }
                            break;
                        }

                        case "commit":
                        {
                            RealTimeTextChanged?.Invoke(""); // 清空预览
                            var fullText = message.Text ?? string.Empty;
                            var injectedPrefix = client.InjectedText;
                            client.InjectedText = string.Empty;

                            if (!string.IsNullOrEmpty(fullText))
                            {
                                HistoryAdded?.Invoke(fullText);

                                if (fullText.StartsWith(injectedPrefix, StringComparison.Ordinal))
                                {
                                    var tail = fullText.Substring(injectedPrefix.Length);
                                    if (!string.IsNullOrEmpty(tail))
                                    {
                                        var injected = _textInjector.InjectText(tail);
                                        LogDiagnostic(injected
                                            ? $"已注入文本: {tail.Length} 字（其中 {injectedPrefix.Length} 字已分段上屏）"
                                            : $"文本注入失败: {tail.Length} 字");
                                    }
                                    else
                                    {
                                        LogDiagnostic($"全部内容已分段上屏: {fullText.Length} 字");
                                    }
                                }
                                else
                                {
                                    LogDiagnostic(
                                        $"识别结果回改了已上屏内容，跳过尾部注入（已注入 {injectedPrefix.Length} 字，commit {fullText.Length} 字）");
                                }
                            }
                            await writer.WriteLineAsync(JsonSerializer.Serialize(ServerMessage.Ack()));
                            break;
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                LogDiagnostic($"客户端断开: {ex.Message}");
            }
            finally
            {
                lock (_clients) _clients.Remove(client);
                UpdateStatus();
                LogDiagnostic($"连接已关闭: {client.Description}");
            }
        }

        private void UpdateStatus()
        {
            var count = _clients.Count;
            if (count == 0)
            {
                StatusChanged?.Invoke("等待手机连接…");
                return;
            }

            // 客户端刚接入、还没发 connect 时 Description 还是占位符「未知设备」，
            // 这时候别拿它当设备名显示（会闪一下），退回台数。
            var named = _clients.FirstOrDefault(c => !string.IsNullOrEmpty(c.DeviceInfo?.Name));
            if (count == 1 && named is not null)
            {
                // 只连一台时带上设备名 —— 跟 Mac 的「已连接: xxx」对齐。
                // 光写「已连接 1 台设备」用户不知道连的是谁。
                StatusChanged?.Invoke($"已连接: {named.Description}");
                return;
            }

            StatusChanged?.Invoke($"已连接 {count} 台设备");
        }

        private void LogDiagnostic(string msg)
        {
            DiagnosticLogged?.Invoke($"{DateTime.Now:HH:mm:ss} - {msg}");
        }

        public void Dispose()
        {
            Stop();
        }

        private class ConnectedClient : IDisposable
        {
            public TcpClient TcpClient { get; }
            public NetworkStream Stream { get; }
            public DeviceInfo? DeviceInfo { get; set; }
            public string Description { get; set; } = "未知设备";

            /// <summary>
            /// 这一段话里已经通过 segment 注入到目标应用的前缀。
            /// commit 到达时只补它后面的尾巴；换段/断开时清空。
            /// </summary>
            public string InjectedText { get; set; } = string.Empty;

            public ConnectedClient(TcpClient client)
            {
                TcpClient = client;
                Stream = client.GetStream();
            }

            public void Dispose() => TcpClient.Dispose();
        }
    }
}
