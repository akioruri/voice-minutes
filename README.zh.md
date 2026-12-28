# 语音纪要 · Voice Minutes

[English](README.md) | 中文文档

把会议录音变成可检索的文字稿与会议纪要：录制 → 转写 → 打点 → AI 纪要与重点解析，
并在你的设备之间通过 iCloud 同步。支持 macOS 与 iOS。

## 功能

- **录音**：录音保存在本地沙盒，云端转写时按静音位置分块。
- **iPhone 实时活动** 在锁屏和灵动岛显示录音状态和时长。展开后可查看打点数量，轻点返回录音。不显示会议标题或正文。
- **转写**：Apple 设备端 Speech（离线、带时间戳）或自定义云端 AI 转写。
- **打点标记**：录制中一键标记重点时刻，标记体现在逐字稿中；可自动对标记处内容
  发起 AI 解析（默认开启，提示词可改）。
- **重点内容块**：手动新增（按钮 / Cmd+Enter）或从时间标记转化；每块独立，可单独
  调用 LLM 解析；手动录入与自动生成内容有区分。
- **会议纪要**：一键生成/重新生成；提示词库支持多条自定义提示词、全局默认与按
  文件夹指定默认，还可让 AI 基于描述自动生成提示词（含标题）。
- **导出**：Markdown、SRT 字幕、PDF、M4A 录音。
- **iCloud 同步**：文件夹、纪要、逐字稿、重点内容跨设备同步；录音按需下载（点击
  播放时），节省本地空间。
- **多语言界面**：简体中文 / English / 日本語；AI 输出语言跟随界面语言。

## 逐句回放

点击转录文字，播放器会从该句的开始时间连续播放。若本机缺少原音，开启 iCloud 同步后会按需下载。下载期间可以改选其他句子，完成后从最后点选的位置起播。若转写服务只提供整段时间，句子分界为估算值。

新录音和导入音频统一保存为 M4A。已有 M4A 直接复制，其余格式在本机转换为 AAC 编码的 M4A，外部源文件保持不变。旧录音按需在导出时转换。SQLite 独立保存每句文字和时间。正式版使用 `VoiceMinutes/`，开发版使用 `VoiceMinutes/Development/`，开发版与 TestFlight 的本地库和同步进度相互隔离，不导入旧测试库。详见[存储结构与 ER 图](CloudKit/Storage.html)。「未分类」按文件夹为空筛选。重新转录、纪要和标注回复只保留最新结果，生成纪要失败时可单独重试。转录句子的上下文菜单可重命名说话人。关闭本机录音上传不会删除云端录音。可选择自动下载，或自动清理 30 天未使用且未固定的下载副本。详见[同步及部署说明](SYNC.md)。

## 环境要求

- macOS 26 / iOS 26 及以上
- 从源码构建需要 Xcode 27

## 安装

- **TestFlight**（推荐）：通过开发者提供的邀请链接安装，macOS 与 iOS 均经 TF
  分发。
- **从源码构建**：`open VoiceMinutes.xcodeproj`，在 Xcode 中 Cmd+R 运行。

## 使用提示

1. 设置 → **模型**：选择转写/纪要服务商并填入 API Key（仅存本机钥匙串），或启用
   Apple 设备端转写。
2. 设置 → **解析**：调整重点解析与打点解析提示词；设置 → **提示词**：管理会议
   纪要提示词库。
3. 设置 → **通用**：开启「通过 iCloud 同步」。**所有设备需登录同一个 iCloud
   账号**才能互通；TestFlight 使用 Production，开发版使用 Development，两者独立同步。
4. 录音结束后在详情页查看逐字稿、打点与重点块，按需生成纪要或导出。

## 换设备与离线使用

卸载前，在「设置 → 通用」确认已显示「已同步」，没有待同步和异常记录，录音也已上传。如果有中断的录音草稿，请打开对应会议重试或另行备份。仅存本机的录音和未上传的编辑无法从 iCloud 恢复。重要录音建议另行导出。

新设备登录同一个 iCloud 账号，使用同一环境的应用，在空资料库点「开启 iCloud 同步并恢复」。录音默认按需下载。出发前可从会议快捷菜单或详情的「更多操作」选择「下载录音并保留离线副本」。换用其他 iCloud 账号后，已绑定的资料库保持独立，切回原账号才能继续同步原库。

## 隐私

[隐私政策](PRIVACY.md) · [技术支持](https://github.com/akioruri/voice-minutes/issues)

请填写无需重定向的 HTTPS API 地址。未配置纪要模型时，转写完成后仅保留文字稿和原有录音、笔记。实时音频与录后音频分别授权。

- 录音与文字稿默认只存在于本机沙盒；开启同步后进入**你自己 iCloud 账号的私有
  数据库**，开发者无法访问。
- API Key 仅存于各设备钥匙串，不参与同步。
- 转写/纪要请求只发往你自己配置的服务商；无分析、无埋点。

## 开发

仓库约定、同步架构与分发流程见 [AGENTS.md](AGENTS.md)。

```bash
# 打 TestFlight 包（随后在 Organizer 中 Distribute App）
xcodebuild -project VoiceMinutes.xcodeproj -scheme VoiceMinutes \
  -configuration Release -destination 'generic/platform=macOS' \
  -archivePath ~/Library/Developer/Xcode/Archives/Mac.xcarchive \
  -allowProvisioningUpdates archive
```

- 界面字符串走 `InterfaceLanguage.text("key")`，新增 key 需同步三份
  `Localizable.strings`。
- 每次上传 TestFlight 前递增 `CURRENT_PROJECT_VERSION`。
- 同步问题诊断：设置 → 通用 的状态详情行，或
  `/usr/bin/log show --predicate 'subsystem == "com.akioruri.voiceminutes"'`。
