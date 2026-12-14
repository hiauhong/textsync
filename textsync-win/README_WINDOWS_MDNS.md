# Windows 局域网发现

TextSync 在 Windows 启动 TCP 服务时，通过系统的 DNS-SD API 发布 `_textsync._tcp.local`。服务实例名是电脑名称，端口与当前监听端口一致。退出或修改端口时会注销旧记录。发布结果可在 Windows 端的诊断日志查看。

手机端在首页连接状态卡里选择同步电脑。Windows 电脑未出现在发现列表时，可在手机「设置 → 添加设备」填入 Windows 的 IP 地址和当前监听端口，再从首页选择它。
