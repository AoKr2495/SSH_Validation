# Windows 设备管理工具

使用 Windows PowerShell 5.1 和独立版 Plink。首次配置后，可以复制整个文件夹到另一台兼容的 Windows 电脑，双击 `DeviceManagement.bat` 打开。

**关机提示：选项 5 会向当前 IP 对应的设备发送 `poweroff`。** 先核对菜单显示的当前目标 IP。看到设备的关机确认提示后，手动输入小写 `y` 并按 Enter 才会将 `y` 送到设备。直接按 Enter 可放弃确认并返回菜单。请在允许关机的维护窗口操作。

## 首次配置

1. 解压 ZIP。从 [PuTTY 官方下载页](https://www.chiark.greenend.org.uk/~sgtatham/putty/latest.html) 的 **Alternative binary files** 下载与 Windows 架构匹配的独立版 `plink.exe`（一般为 64-bit x86，ARM 设备选 Arm）。把它放到与 `DeviceManagement.bat` 相同的文件夹，无需安装或配置 PATH。
2. 确认设备在受控生产网络上。在工位电脑上的本地副本中，修改 `DeviceManagement.ps1` 顶部的 `$InitialPassword` 和 `$ProductionPassword`。选项 1 使用默认密码登录并改为生产密码，选项 2–5 使用生产密码登录。
3. 双击 `DeviceManagement.bat`。启动器使用进程范围的 `RemoteSigned`。如果 Windows 将解压后的脚本标为来自互联网，核对脚本来源和内容后，在 `DeviceManagement.ps1` 的文件属性中选择“解除锁定”（若有此选项）。如电脑由组织管理，以组织的脚本执行策略为准。

## 菜单

| 选项 | 操作 |
| --- | --- |
| 1 | Change Password，使用设备首次登录时的改密交互 |
| 2 | Validation CTD，查看本地时间、网络和 CTD 版本 |
| 3 | Validation SRA 5.1，进入 `sra`，查看时间、网络和指定配置 |
| 4 | Validation SRA 5.2 / 5.2.3，使用 `xsa` 模块执行对应验证 |
| 5 | Poweroff，使用独立 SSH 会话关闭当前设备，由用户确认 |
| 0 | Exit，回到 IP 输入界面 |

输入 `53` 或 `110` 会补全为 `192.168.5.53` 或 `192.168.5.110`。标准点分十进制 IPv4 地址（如 `10.150.5.85`）按原样使用。结束操作后回到当前 IP 的菜单，选择 `0` 后可以换 IP，也可以输入 `Q` 关闭工具。

## 连接和凭据

- 操作人员输入目标 IP 和菜单编号即可开始。每次操作先由 Plink 探测当前 IP 的主机密钥，再用该密钥建立本次独立命令会话。自动信任范围仅限本次连接。设备更换但继续使用同一 IP 时，下次操作会采用新设备的密钥；如果探测与正式连接之间密钥发生变化，则连接失败，确认设备后可重新选择菜单。
- 探测使用一次性逻辑主机名，正式连接使用本次探测所得密钥。两步均不写入或清除 PuTTY 主机密钥缓存。操作会话使用 `admin`、SSH 端口 22 和远程 PTY，输入通过专用管道发送，设备输出显示在当前终端。
- 固定密码以明文集中配置，只适用于隔离的受控生产线。自动信任主机密钥无法独立验证同一 IP 当前对应哪台设备，因此使用前应确认工位网络和目标接线。公开仓库中的密码配置为空。填入密码后的本地副本仅分发到授权工位，请勿提交到仓库。SSH 登录密码会临时写入仅分配给当前账户的本地目录供 Plink 的 `-pwfile` 使用。正常退出和异常清理时会尝试删除该目录；强制关闭工具或系统掉电后，检查并删除本地应用数据目录下残留的 `DeviceManagement-*` 文件夹。
- 改密和 Validation 保留原命令各自的固定等待时间。相邻且没有等待的文字与 Enter 合并为一次写入。Enter 发送单个 CR，Poweroff 的关机确认只转发用户输入的单个 `y`。在批处理模式下，Plink 自身的登录确认提示会被跳过，原序列的初始 Enter 仍会写入设备会话。
- 固定延时无法判断设备是否已到达预期提示符。选项 1 只适用于会进入首次登录改密流程的设备。Validation 发完命令后会保留终端输出，等待你查看或截图，按 Enter 后才清理本次 SSH 会话并返回菜单。Poweroff 使用两次初始 Enter 进入设备主 CLI，随后发送 `poweroff` 并等待手动确认。改密发送完毕或手动确认关机后，本地工具最多再等待 15 秒，仍连接时会关闭本地 Plink。请查看实际输出确认操作结果。

## 验证

如需在 Windows 上离线查看实际的命令计划，请在解压目录的命令提示符运行 `DeviceManagement.bat -Preview`。预览可用于检查 IP 补全、菜单、每一步输入及其等待时间，需要退出时在 IP 提示处输入 `Q`。预览无需 Plink、密码或设备连接。

已在 macOS 上通过 PowerShell 7 比对五项操作的离线命令计划，并通过模拟 Plink 检查同 IP 密钥更换、连接失败、改密输入、验证和手动关机。Windows 双击启动、真实 Plink 会话及设备操作尚未实测。

参考 [Plink 命令行手册](https://the.earth.li/~sgtatham/putty/latest/htmldoc/Chapter7.html)。
