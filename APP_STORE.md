# 语音纪要 · App Store 送审准备

2026-12-28 检查，候选版本 1.0.0 (3)，支持 iPhone 和 Mac，最低系统版本均为 26.0。以下是草稿，未写入线上。

## 发布前核对

- [ ] [分发后台](https://appstoreconnect.apple.com/apps/6838159118/distribution) 的 iOS 草稿为 0.1.0，macOS 为 1.0。两端改为 1.0.0。类别沿用工具。检查各语言版权、审核联系信息、分级、内容权利、价格、销售范围和发布方式。若希望手动发布，保存前明确选择。
- [ ] 两端 TestFlight 1.0.0 的 1、2 均标为内部。用 Organizer 的 App Store Connect 分发方式重新上传两端归档，避开 TestFlight Internal Only。先验证签名、生产 CloudKit 与推送环境、扩展及隐私报告，再选择处理完成的构建。后续上传前查最新构建号。
- [ ] 两端技术支持网址为空。可用 https://github.com/akioruri/voice-minutes/issues ，上线前确认能公开访问并有人响应。禁止公开提交录音、个人资料和密钥。
- [ ] 隐私政策网址为空。发布 PRIVACY.md 后，匿名验证 https://github.com/akioruri/voice-minutes/blob/main/PRIVACY.md 可访问再填入。若已有独立网站，优先使用稳定的公开页面。
- [ ] App 隐私问卷须覆盖两个平台。按实际服务协议核实音频、其他用户内容、凭据关联、请求日志及留存期限。检查服务商是否超出实时请求所需时间保留数据、是否关联身份、是否用于训练或其他目的。若构成收集，按实际用途填报并同步更新清单和政策。不能仅凭使用个人密钥、私有 iCloud 或无开发者服务器认定不收集。
- [ ] 验证参与者同意、拒绝麦克风、锁屏录音、来电中断、实时活动停止、分别拒绝实时及录后上传、授权重置、离线转写、跨设备恢复与永久删除。使用独立测试资料库和虚构数据。
- [ ] 检查媒体管理中的实际截图数。分别上传 iPhone 与 Mac 实际界面，优先展示录音打点、逐字稿定位、纪要和导出。避免出现真实会议或密钥。没有原生 iPad 目标。
- [ ] 应用无自建账号。复核两端审核表单是否误选必须登录。为云端功能准备审核方可用的受限测试访问方式，单独通过安全审核字段提供，勿放入仓库或公开描述。

## 简体中文

**推广文本**

录音时记下重点，回听时点按逐字稿直达原音。可选用设备端转写，也可以连接自己的 AI 服务生成会议纪要。

**描述**

语音纪要帮你在 iPhone 和 Mac 上整理会议、访谈和课堂录音。

- 录制或导入音频，边听边记下重点。
- 选择 Apple 设备端语音识别，或连接你配置的云端服务。
- 在逐字稿中搜索内容，点按句子回听原音。
- 用自定义提示词生成纪要，逐条分析重点。
- 导出 Markdown、PDF、SRT 字幕或 M4A 录音。
- 可选择通过个人 iCloud 同步，按需下载录音。

本机转写需设备和语言支持，首次使用可能需下载模型。云端转写、AI 纪要及分析需自行配置兼容服务和 API 密钥，服务商可能收费。经授权后，相应音频或文字会发送至所选服务。请在录音前征得参与者同意，并核对 AI 输出。

**关键词**

逐字稿,字幕,速记,语音识别,笔记,录音笔,总结,SRT,PDF,iCloud,访谈,课堂

## English

**Promotional text**

Mark key moments as you record. Tap a sentence to hear it again. Transcribe on device or connect your own AI service for meeting minutes.

**Description**

Capture meetings, interviews and lectures on iPhone and Mac. Record or import audio, add notes and marks, search the transcript and tap a sentence to play it back. Use custom prompts to generate minutes and analyze individual highlights. Export Markdown, PDF, SRT subtitles or M4A audio. Optionally sync with your private iCloud database and download recordings on demand.

Apple on-device transcription requires a supported device and language and may need a model download. Cloud transcription, AI minutes and analysis require your own compatible service and API key. Provider fees may apply. With your permission, relevant audio or text goes to the service you choose. Obtain consent before recording and check AI output for accuracy.

**Keywords**

transcript,notes,recorder,interview,lecture,dictation,subtitles,summary,SRT,PDF,iCloud

## 日本語

**プロモーション用テキスト**

録音中に大切な場面をマーク。文字起こしの一文をタップするだけで、その場面を聞き直せます。端末内での文字起こしや、お使いの AI サービスによる議事録作成に対応しています。

**説明**

iPhone と Mac で会議、取材、講義の音声を整理できます。録音や音声ファイルの読み込み、メモやマークの追加、文字起こしの検索、文ごとの再生が可能です。独自のプロンプトで議事録を作成し、要点を個別に分析できます。Markdown、PDF、SRT 字幕、M4A 音声で書き出せます。必要に応じて個人の iCloud で同期し、録音をダウンロードできます。

Apple の端末内文字起こしには対応端末と言語が必要です。初回にモデルのダウンロードが必要な場合があります。クラウド文字起こし、AI 議事録、分析にはご自身の対応サービスと API キーが必要です。サービスの利用料が発生する場合があります。許可した音声やテキストは選択したサービスに送信されます。録音前に参加者の同意を得て、AI の出力内容をご確認ください。

**キーワード**

議事録,音声認識,文字起こし,録音,メモ,会議,取材,講義,字幕,要約,SRT,PDF

## Review notes

Voice Minutes has no app account or sign-in requirement. On a supported physical device, open Settings → Models → Speech Recognition → On Device. Choose a supported language and download speech resources if prompted. Leave the summary provider unconfigured. Record a short sample, add a mark, stop and open the transcript. Tap a sentence for playback. This path requires no API key.

Cloud processing is optional. In Settings → Models configure the test provider and models using the separate review access details. Select a recording and generate minutes. The app requests permission before sharing content. Live microphone streaming and post-recording uploads have independent permissions. Reset them in Settings → Models. The privacy policy is in Settings → General. iCloud sync is optional. On iPhone, background audio supports recording, and Live Activities display recording status without meeting content.

## 验证与依据

运行 `bash Tests/run.sh`，构建两端 Release，再执行 `python3 Tests/check_release.py /path/to/DerivedData/Build/Products`。该脚本不验证签名、服务商留存策略或后台问卷。

[内部构建限制](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/) · [审核指南 2.1、2.3、2.5.14、5.1](https://developer.apple.com/app-store/review/guidelines/) · [隐私标签](https://developer.apple.com/app-store/app-privacy-details/) · [必需理由 API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)
