# Windows 设备管理工具

使用 Windows PowerShell 5.1 和独立版 Plink。首次配置后，可以复制整个文件夹到另一台兼容的 Windows 电脑，双击 `DeviceManagement.bat` 打开。

**选项 5 使用设备原生关机确认。** 看到 `Performing Power Off... Are you sure [y/N]` 后，输入小写 `y` 并按 Enter 确认。输入小写 `n` 并按 Enter，或直接按 Enter，交由设备取消。请在允许关机的维护窗口操作。

## 首次配置

1. 解压 ZIP。从 [PuTTY 官方下载页](https://www.chiark.greenend.org.uk/~sgtatham/putty/latest.html) 的 **Alternative binary files** 下载与 Windows 架构匹配的独立版 `plink.exe`（一般为 64-bit x86，ARM 设备选 Arm）。把它放到与 `DeviceManagement.bat` 相同的文件夹，无需安装或配置 PATH。
2. 确认设备在受控生产网络上。在工位电脑上的本地副本中，修改 `DeviceManagement.ps1` 顶部的 `$InitialPassword` 和 `$ProductionPassword`。选项 1 使用默认密码登录并改为生产密码，选项 2–5 使用生产密码登录。
3. 双击 `DeviceManagement.bat`。启动器使用 `-ExecutionPolicy Bypass`，仅为本次启动的 Windows PowerShell 进程设置执行策略，无需管理员权限或更改系统执行策略。公司组策略优先。如果组策略限制脚本或要求签名，请使用公司批准的部署方式。[Microsoft Windows PowerShell 5.1 执行策略说明](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.security/get-executionpolicy?view=powershell-5.1)

迁移时复制完整文件夹。启动器通过 `%SystemRoot%` 找到 Windows PowerShell，通过 `%~dp0` 找到同目录脚本。脚本从自身所在目录加载 `plink.exe`，密码配置在脚本顶部，临时登录文件使用当前用户的 Windows 本地应用数据目录。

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
## Change Password

选项 1 使用设备首次登录时的强制改密流程。只有收到 `Current password:`、`New password:` 和 `Retype new password:` 或等效提示后，工具才依次发送默认密码、生产密码及确认密码，每次以回车（CR）提交。每个提示最多等待 60 秒。

改密和验证登录期间会显示设备原始提示和诊断。若设备回显配置中的密码，工具会将其替换为 `[redacted]`，包括分段到达的回显。工具会识别 `password unchanged`、`Authentication token manipulation error` 等失败信息。改密会话结束后，用生产密码重新建立 SSH 会话，看到正常的 Admin Shell 提示符后才报告成功。验证登录失败时，请根据工位流程核对设备当前密码状态。

## Validation 输出和截图

- 选项 2–4 同时读取并实时显示 Plink 的标准输出和标准错误。CTD 保留一次初始化 Enter，SRA/XSA 保留两次。每条业务命令等待设备重新显示预期的 CLI 提示符，原有延时作为最低间隔。
- 主 CLI 使用 `[admin@主机名]#`，CTD 使用 `[admin@主机名][ctd]#`。提示符可以没有换行，也可以分多段到达。SRA/XSA 暂支持类似 `[admin@主机名][模块]#` 的格式及以模块名开头、以 `>` 或 `#` 结束的提示符。现场设备格式有差异时，可修改脚本顶部的 `$ValidationPrompts`。
- 最后一条 `exit` 返回主 CLI 后，工具结束本地 Plink 会话、读完两路输出，然后显示 **Press ENTER to return to the menu...**。此时可以不限时截图，按 Enter 回到当前 IP 的菜单。Validation 不发送关机命令或关机确认。
- SSH 主机密钥探测最多等待 15 秒。Validation 的首个预期提示符和每条命令的预期提示符分别最多等待 60 秒。断线或提示符超时后，工具会显示原因、保留已有输出，并等待按 Enter 返回。
- 在经典 Windows 控制台中，如果 QuickEdit 或标记模式进入文本选区，输出可能暂时停住。按 Esc 退出选区，建议等到返回菜单提示出现后再选取或截图。工具不更改控制台设置。[Windows 控制台选择说明](https://learn.microsoft.com/en-us/windows-server/administration/windows-console-changes)

## Poweroff

Poweroff 建立独立 Plink 会话，发送两次初始 Enter 和 `poweroff`，最多等待 30 秒识别设备的原生确认提示。工具只在识别该提示后读取操作者输入。操作者确认时，工具将 `y` 和回车（CR）一起写入当前 Plink 会话并立即刷新输入流。取消仍发送 `n` 或单独的回车，然后结束本地会话。输入 `y` 后最多等待 30 秒让 SSH 断开，再清理本地进程并返回当前 IP 的菜单。SSH 断开本身无法确认设备已关机。

## 验证

如需在 Windows 上离线查看实际的命令计划，请在解压目录的命令提示符运行 `DeviceManagement.bat -Preview`。预览可用于检查 IP 补全、菜单、每一步输入、最短等待时间和预期提示符，需要退出时在 IP 提示处输入 `Q`。预览无需 Plink、密码或设备连接。

已在 macOS 上使用 PowerShell 7 和模拟 Plink 检查慢速网络信息、无换行和分段提示符、延迟退出、输出读完后再等待截图、断线和超时、连续验证不同 IP、分段改密提示、密码回显隐藏、明确失败检测和重新登录验证，以及 Poweroff 原生提示分段到达、手动确认的 `y` + CR 字节序列、取消和超时。改密修复使用模拟 Plink 验证，尚未在 Windows PowerShell 5.1 或真实设备上复测。

参考 [Plink 命令行手册](https://the.earth.li/~sgtatham/putty/latest/htmldoc/Chapter7.html)。
