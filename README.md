# SimDeck

**SimDeck** 是一款面向多卡与海外保号用户的 **iOS / iPadOS 17+ 原生 SwiftUI + SwiftData** 全能 SIM / eSIM 管理与纯用户态 VoWiFi 软网关应用。

无需 `NetworkExtension` / `CloudKit` / 越狱，配合 USB CCID 读卡器（iPad / iPhone 拓展坞）或蓝牙读卡器，即可在一台设备上完成 **全球 228 国卡面保号管理、eSIM 写卡切卡、VoWiFi 高清语音通话与长短信收发、多卡定时巡检、Telegram 远程控卡、以及局域网安全 Web/API 软网关**。

---

## 核心功能与使用指南

### 1. 我的卡片（全球 228 国卡面、保号、账单、外观）
- **添加与管理卡片**：点右上角 `+` 添加卡片；输入中文或英文国家名（如「菲律宾」「英国」「美国」）自动联想并填入 ISO 代码与国际区号（自动与号码分隔两格）；支持直接从 Apple App Store 检索并缓存运营商官方图标。
- **228 张内置全球国旗地标卡面**：覆盖全球所有主权国家及海外领地（与内置 `CountryLookup` 表 100% 对齐），也支持长按卡片自定义相册背景或切换主题。
- **一键保号 & 提醒**：每张卡支持自定义保号周期（天），点击卡片上的「保号」按钮确认后自动延后到期日、记录保号历史，并同步安排系统本地通知（到期前指定天数上午 09:00）。
- **分组、自定义排序与绑定账号**：点击右上角 `⋯` 菜单可管理分组、拖拽自定义卡片顺序；卡片详情页可记录该号码绑定的银行、PayPal、Telegram 等服务备忘与消费账单。
- **保号日历 & 账单统计**：点右上角日历图标，可按月查看所有卡到期分布、按币种统计月度/单卡花费趋势（跨年自动按 `yy/MM` 区分），并支持一键导出 UTF-8 CSV。
- **更换 App 图标**：右上角 `⋯` → **「更换 App 图标」**，内置默认经典 + 5 款不同画风图标（赛博霓虹、包豪斯陶瓷、黑金奢华、蒸汽波像素、浮世绘剪纸），点击即可切换桌面图标。
- **纯黑挂机模式**：右上角 `⋯` → **「纯黑挂机模式」**，适合 iPad 夜间插电挂机，OLED 纯黑防烧屏像素漂移，双击屏幕退出。
- **加密备份与恢复**：右上角 `⋯` → **「备份与恢复」**，支持普通 JSON 或 **AES-256-GCM 密码加密备份**（PBKDF2-HMAC-SHA256 12 万次派生）；短信、通话、激活码库默认关闭可按需勾选；恢复时自动识别明文/加密格式并按 ICCID 智能映射合并。

### 2. 读卡器 & eUICC 管理（USB CCID / BLE / 双读卡器 / 巡检 / 工程箱）
- **USB / 双读卡器快切**：插上兼容 CCID 的 USB 读卡器即可自动识别 eUICC（如 9eSIM / 5ber / eSTK 等），拓展坞接多个读卡器时顶部出现多槽位快切条并支持给卡槽设备注名。
- **写入、切换、重命名与删除 Profile**：点右上角 `+` 扫码或粘贴 `LPA:1$...` 下载写入新 eSIM；支持查看 eUICC 剩余存储空间与待处理通知（`Notifications`）。
- **未启用激活码库 & LPA 解析**：右上角 `⋯` → **「未启用激活码库」**，把暂未下载的 LPA 激活码加密存放在本机 Keychain，随时解析、生成二维码或一键写入读卡器。
- **多卡定时巡检（收积压短信 & 自动保号）**：右上角 `⋯` → **「多卡定时巡检」**。可勾选需要轮巡的沉睡卡、设定每张卡驻留秒数（20–120s）与每日定时时间（也可通过 Telegram `/patrol` 远程触发）。巡检时依次切卡 → 拉起 VoWiFi 收取 SMSC 积压短信 → 可选到期自动发送保号短信 → 结束后自动切回原主力卡并恢复主力 VoWiFi，同时向 Telegram 发送巡检战报。
- **eUICC 工程工具箱**：右上角 `⋯` → **「eUICC 工程箱」**，包含 3 个极客工具：
  - **芯片 Info2 透视**：读取 `ES10b GetEUICCInfo2`，查看 SGP.22 版本、固件版本、空闲 NV/RAM 与信任的 GSMA CI 根证书列表。
  - **卡内短信（`EF_SMS`）读取**：插上实体 SIM 卡时读取芯片中残留的传统短信，并可一键导入到「信息」页。
  - **交互式 APDU 终端**：支持常用指令一键填充、自定义十六进制 APDU 发送与 SW 状态字中文释义。

### 3. 纯用户态 VoWiFi（IKEv2 / ESP / IMS 语音 & 长短信）
- **一键拉起 Wi-Fi Calling**：在「读卡器」页打开 VoWiFi 开关，即可通过读卡器内的真实 USIM 执行 EAP-AKA 鉴权、建立纯用户态 IPsec/ESP 隧道并完成 IMS SIP 注册（支持 IPv4/IPv6、DoH 绕过 Fake-IP、RFC 7296 DPD 保活响应、定期 `re-REGISTER` 401 重鉴权）。
- **高清语音通话 & 录音转写翻译**：在「电话」页支持拨打/接听语音电话，内置 `OpenCoreAMR` + `VoAMRWBEnc` 真编解码（**AMR-WB 16kHz / AMR-NB / G.711 PCMU·PCMA**）、RFC 4733 DTMF 按键、80ms 丢包跳帧抖动缓冲、实时通话质量 HUD（Codec / RX·TX 包数 / 抖动 / 跳帧）、**本地双声道混音 WAV 录音**、以及**实时语音转写与翻译**（iOS 18+ 支持系统离线翻译，iOS 17+ 可选配置兼容 OpenAI 接口）。
- **多段超长短信（UDH CSMS）**：在「信息」页支持 SMS over IP 原生收发，自动处理 3GPP TS 23.040 多段长短信（GSM-7 >160 字节 / 中文 UCS-2 >70 字自动拆分与乱序重组，25 秒超时兜底不丢消息），并提供常用短信模板与只读通讯录姓名显示。
- **防打断后台保活 & 可选自动重连**：静音混音维持夜间熄屏不断线，自动监听 iOS 音频中断并在闹钟/Siri 结束后自恢复；VoWiFi 配置页提供 **「断线自动重连（默认关闭）」** 开关（指数退避 1–5 次）与 **运营商一键预设库** + **脱敏 Wireshark `.pcap` 抓包导出**。

### 4. 短信转发、自动化规则引擎 & Telegram 多 Bot 远控
- **多 Bot 转发与远程控制**：在「信息」页右上角打开 **「转发与 TG 控制」**，支持同时配置多个 Telegram Bot（每个 Bot 支持多个白名单 Chat ID）、Bark 与通用 Webhook，失败自动退避重试最多 3 次。
- **Telegram 可视化操控面板**：启用远控后自动注册 Bot 左下角 `☰` 菜单与底部快捷键盘，支持 `/menu`、`/status`、`/list`（一键切卡）、`/vowifi on|off`、`/sms`（交互向导及转发短信一键「↩️ 回复」）、`/recent`、`/log`、`/patrol`（远程多卡巡检），以及 VoWiFi 断线通知、USB 读卡器拔插告警和每日定时心跳简报。
- **短信自动化规则引擎**：在转发设置页点 **「短信自动化规则引擎」**，可按发件人、正文关键词/正则、所属卡线路配置规则，实现**屏蔽广告短信、定向分流给指定 Bot、自适应推送飞书/钉钉/企业微信 Webhook、自动标已读或带 60 秒防死循环冷却的自动回复**，内置规则测试沙盒。

### 5. 网关（Bonjour 发现 + 本机局域网安全 Web/API 软网关）
- **局域网发现与测速**：搜索局域网 `_simdeck._tcp` / `_http._tcp` 网关并管理端点。
- **本机局域网 Web / API 服务（安全模式）**：位于「网关」页顶部，**默认彻底关闭（零开放端口）**。开启后可在同一私网或 Tailscale 隧道内用电脑浏览器打开 `http://<iPad局域网IP>:8765` 访问 Web 控制台或调用 REST API（`GET /api/status`、`/api/profiles`、`/api/sms`、`POST /api/sms/send`、`/api/profiles/switch`、`/api/vowifi/start|stop`）。
  - 内置 5 道安全防线：默认关闭 + 自动定时关闭倒计时、256-bit 随机 Bearer Token（Keychain 存放 + 一键轮换 + 常量时间校验）、同 IP 连续错 5 次锁定 10 分钟、默认仅只读（写操作需单独授权）、仅放行私网/Tailscale IP。

### 6. 隐私与安全设计
- **Face ID / Touch ID 应用锁 & 后台切屏模糊**，以及「一键截图打码模式」（隐藏手机号、ICCID、绑定账号与短信正文）。
- 所有敏感凭据（TG Bot Token、Bark/Webhook URL、翻译 API Key、LPA 激活码库、局域网 Bearer Token）均保存在 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`），确保熄屏后台稳定运行且不落明文。

---

## 目录结构

```text
SimDeck/
├── project.yml                        # XcodeGen 工程配置（含 SimDeckTests、OpenCoreAMR、VoAMRWBEnc）
├── SimDeckTests/                      # 核心逻辑回归单元测试
└── SimDeck/
    ├── App/                           # SimDeckApp、RootTabView、AppContainer
    ├── Core/
    │   ├── CountryLookup.swift        # 全球 228 国 E.164 / MCC / 中英文搜索映射
    │   ├── Models/                    # SwiftData 模型（SimCardRecord、CardBillRecord、GatewayEndpoint）
    │   ├── Persistence/               # 非破坏性 SwiftData 初始化与错误恢复页
    │   ├── Security/                  # KeychainStore、PrivacyManager
    │   ├── Contacts/                  # 只读通讯录匹配
    │   └── UI/                        # 主题组件、AppIconPickerSheet（6 款图标切换）
    ├── Features/
    │   ├── Cards/                     # 卡面网格、228 国主题、保号日历/账单图表、分组排序、加密备份、挂机底座
    │   ├── Reader/                    # USB CCID & BLE 读卡器、ES9+、多卡巡检、LPA 码库、eUICC 工程箱
    │   ├── VoWiFi/                    # IKEv2、UserspaceESPTunnel、IMSClient、PCAP 抓包与预设、防打断后台保活
    │   ├── Messages/                  # SMSPDU（UDH 长短信）、转发队列、规则引擎、多 Bot TG 控制器
    │   ├── Phone/                     # AMR-WB/NB + G.711 RTP 引擎、本地 WAV 录音、实时转写与翻译
    │   └── Gateway/                   # Bonjour 发现、外部网关客户端、局域网安全 HTTP/Web 服务
    ├── Resources/                     # Info.plist、Entitlements、228 国卡面与 6 套 AppIcon
    └── Vendor/AMR/                    # OpenCoreAMR & VoAMRWBEnc（Apache 2.0）
```

---

## 本地编译 / 云端构建

### 本地编译（macOS + Xcode 16+）
```bash
brew install xcodegen
xcodegen generate
open SimDeck.xcodeproj
```

### 无签名 IPA 构建（CI / Codemagic）
- 仓库支持通过 XcodeGen 生成工程并导出无签名 `.ipa`（最小权限配置，支持 TrollStore 或个人签名工具重签安装；如需使用 USB CCID 读卡器，签名证书需包含 `com.apple.security.smartcard` 权限）。
- 单元测试位于 `SimDeckTests/SimDeckCoreLogicTests.swift`，覆盖加密备份、长短信拆分重组、短信/通话去重裁剪、规则引擎、私网 IP 过滤、SIP 脱敏 PCAP 导出与 ESP 常量时间校验。
