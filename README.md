# MacTools

> 一个进程，替代一堆常驻小工具。

macOS 上不缺好用的工具，但它们通常各自开机启动、各自常驻、各自申请权限：滚动增强一个、罗技鼠标驱动一个、显示器控制一个、代理客户端一个。结果是菜单栏挤满图标，后台跑着多个互不相干的进程，权限也要重复授权。

MacTools 的目标是**把这些能力收进一个原生菜单栏应用**：单一进程、单一登录项、一套权限、一个设置窗口。它的能力建立在 [Clash / mihomo](#第三方与致谢)、OpenLogi、Mac Mouse Fix、MonitorControl 等项目的协议与交互经验之上，用 Swift 重新实现并整合。

- 原生 Swift / SwiftUI，无 Electron，无特权 helper
- 菜单栏常驻（`LSUIElement`），设置窗口按需打开
- 全部功能在用户态完成：DDC/CI 走 IOKit，鼠标走 HID++，滚动走 `CGEventTap`

## 功能

### 滚动增强
- 平滑滚动与滚轮反向，基于 MMF 的曲线模型（`MMFCurves`）
- 滚动动画进行中移动指针到其他窗口时立即停止，惯性不会带到新页面
- 速度、平滑级别可调，支持按 App 覆盖
- 事件层授权后即可工作，不注入其他进程

### 罗技设备（HID++）
- 电量读取与低电量提醒（低于 10% 时提示，充电时不打扰）
- DPI、滚轮模式（棘轮 / 自由滚动）与自动切换阈值
- 拇指滚轮、按键重映射与手势按钮
- 设备图来自 OpenLogi 资源库（可关闭自动下载）
- 通过标准 HID 接口通信，只需「输入监控」权限，无需 root

### 显示器控制
- 外接屏：通过 DisplayPort AUX 上的 DDC/CI（VCP `0x10` 亮度、`0x62` 音量）读写
- 内置屏：通过 `DisplayServices` 读取与调节，必要时回退到 gamma 映射
- 接管键盘亮度/音量键，并显示 HUD；音量 OSD 接管仅在声音输出为对应外接屏时生效
- 逐显示器保存与重置设置
- 写入请求串行化并做缓动，避免连续按键时丢包或跳变

### VPN（Clash / mihomo）
- 内置 mihomo 内核（LZMA 压缩资源，首次使用时解压）
- 支持 Clash / Mihomo 订阅链接、订阅自动更新、本地配置副本
- 节点选择、代理模式、接管方式、系统代理、实时速率图表
- 节点延迟测试、网络测试站点、IP 信息与状态信息
- 直连站点：可自行添加政府及特殊站点，代理开启时仍走本机网络

### 网络与磁盘测速
- 网络测速：系统 `networkQuality` 给出权威上下行，实时曲线直接读取网卡计数器；结束后展示公网 IP、运营商与测速节点
- 宽带测速强制直连：`networkQuality` 走 HTTP/3（HTTP 代理无法隧道），IP 与节点识别也绕过系统代理，结果反映运营商链路而非代理出口
- 时延取 TCP 握手均值与抖动；表盘采用 0–5 Gbps 对数刻度
- 磁盘测速：卷信息识别（外置 / USB / 固态 / 文件系统），顺序读写 1 GB、小文件 500×5 MB、4K 随机 QD1/QD32
- 持续写入 8 GB / 16 GB，按秒采样并标出峰值、稳定值与掉速位置
- 读取使用 `F_NOCACHE`，写入为伪随机数据并定期 `F_FULLFSYNC`；测试目录自动清理

### 菜单栏与通用
- 菜单栏实时上下行速率、鼠标电量速览
- 登录时自动启动、菜单栏图标显示与隐藏
- 权限状态一屏查看，一键跳转系统设置

## 系统要求

- macOS 14 Sonoma 及以上
- Apple Silicon（arm64，不提供 Intel 构建）
- Xcode 16+ / Swift 6（`swift-tools-version: 6.0`，语言模式 v5）

## 构建与运行

```bash
cd MacTools

# 调试构建 + 启动
./script/build_and_run.sh run
```

`script/build_and_run.sh` 支持以下模式：

| 模式 | 作用 |
| --- | --- |
| `run` | 构建、组装 `dist/MacTools.app`、签名并启动 |
| `debug` | 在 lldb 中运行二进制 |
| `logs` | 启动并跟踪应用日志 |
| `telemetry` | 启动并跟踪子系统日志 |
| `verify` | 构建后启动并检查进程存活 |

Release 构建：

```bash
swift build -c release --arch arm64
```

生成的 `.app` 使用本机自签名证书 `MacTools Local Signing` 签名。macOS 从「包标识 + 证书」推导 TCC 的 designated requirement，所以重建后辅助功能和输入监控的授权依然有效，不必每次更新重新授权；证书只存在本机钥匙串，不随安装包分发。

首次在新机器上构建前，先生成并信任这张证书（只需一次，过程中需要输入登录密码）：

```bash
SIGN_DIR="$HOME/Library/Application Support/MacTools/Signing"
mkdir -p "$SIGN_DIR" && chmod 700 "$SIGN_DIR"
cat > "$SIGN_DIR/request.cnf" <<'CNF'
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no

[ dn ]
CN = MacTools Local Signing
O = MacTools

[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" -config "$SIGN_DIR/request.cnf"
security import "$SIGN_DIR/key.pem" -k ~/Library/Keychains/login.keychain-db -A -T /usr/bin/codesign
security import "$SIGN_DIR/cert.pem" -k ~/Library/Keychains/login.keychain-db -A -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db "$SIGN_DIR/cert.pem"
```

证书缺失时构建脚本会回退到 ad-hoc 签名，并打印一条警告。

打包成 DMG：

```bash
# 在暂存目录里放好 MacTools.app、指向 /Applications 的符号链接，
# 以及 .background/background.png（窗口背景）和 .VolumeIcon.icns（卷图标）。
ln -sfn /Applications <暂存目录>/Applications
hdiutil create -volname "MacTools 1.1.7" -srcfolder <暂存目录> \
  -ov -format UDZO MacTools-1.1.7.dmg
```

窗口尺寸、128 pt 图标位置、背景图与卷图标由 Finder 写入镜像的 `.DS_Store`；`Resources/InstallerBackground.png` 是安装窗口的背景原图。

## 权限

| 权限 | 用途 | 是否必需 |
| --- | --- | --- |
| 辅助功能 | 注册 `CGEventTap`，实现平滑滚动与媒体键接管 | 滚动/亮度按键需要 |
| 输入监控 | 通过 `IOHIDDevice` 访问 HID++ 设备 | 鼠标功能需要 |
| 蓝牙 | 在权限页展示蓝牙授权状态 | 可选 |

不需要安装内核扩展，也不需要以 root 运行。

## 目录结构

```
Sources/
  MacToolsKit/            # 与 UI 无关的核心能力
    Event/                # 事件层：CGEventTap、滚动引擎与动画
    ScrollMath/           # MMF 曲线、滚动物理与分析
    HIDPP/                # HID++ 协议、报文与按键重映射
    System/               # 权限检查
  MacToolsApp/            # 菜单栏应用与设置界面
    App/                  # 入口、菜单栏、AppDelegate
    Services/             # 设备、显示器、VPN、网络与磁盘测速、登录项等
    Stores/               # 应用状态
    Views/                # 设置窗口与菜单栏面板
  hidprobe/               # 开发期 HID++ 诊断工具，不随应用分发
Resources/                # 图标与 mihomo 内核压缩包
script/                   # 构建脚本
```

## 开发说明

- `hidprobe` 只用于协议诊断，`Package.swift` 中已注明不会进入应用包
- 所有 DDC/CI 写入都在串行队列上执行；连续按键会合并成缓动步进
- VPN 内核首次使用时会从 `Resources/mihomo.lzma` 解压到 `~/Library/Application Support/MacTools/vpn/`

## 第三方与致谢

本项目的功能设计与协议实现参考了以下项目，感谢它们的作者与社区：

| 项目 | 用途 | 许可证 |
| --- | --- | --- |
| [Clash](https://github.com/Dreamacro/clash) / [mihomo](https://github.com/MetaCubeX/mihomo) | VPN 内核与订阅/配置格式 | GPL-3.0 |
| [OpenLogi](https://openlogi.org) | 设备图片资源库 | 见上游仓库 |
| [Mac Mouse Fix](https://github.com/noah-nuebling/mac-mouse-fix) | 滚动曲线与交互设计参考 | 见上游仓库 |
| [MonitorControl](https://github.com/MonitorControl/MonitorControl) | 显示器 DDC/CI 与媒体键思路参考 | MIT |

各项目的版权归原作者所有，使用与分发时请遵循其各自许可证。仓库内置的 mihomo 二进制遵循 GPL-3.0，其源代码见 [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)。

## 许可证

本项目以 [GNU General Public License v3.0](LICENSE) 发布。

## 免责声明

VPN 相关功能仅供学习与合法用途，请遵守所在地法律法规与服务提供商的使用条款。
