# FeiE

FeiE 是一款面向 iOS 和 macOS 的本地电子书阅读器，支持 **EPUB 和 TXT**。你可以按目录跳转、调整阅读样式，或接入 Azure Speech，让应用从当前阅读位置开始朗读并高亮正在播放的段落。

## 阅读与听书

| 功能 | 使用方式 |
| --- | --- |
| 本地书架 | 导入本机书籍，保存阅读进度，下次打开时接着读。 |
| EPUB 阅读 | 通过目录定位章节，保留书内图片和排版，跟随书内链接跳转。 |
| TXT 阅读 | 自动识别常见文本编码，调整字号和阅读主题。 |
| 语音朗读 | 试听音色、调整语速，利用预取和本地音频缓存减少等待。 |
| iOS 播放控制 | 通过锁屏、控制中心和实时活动控制朗读。 |
| macOS 全文搜索 | 在 EPUB 或 TXT 中搜索关键词，查看命中段落并跳转。双击正文可从段首朗读。 |

## 从源码运行

使用安装了 Xcode 的 Mac，在仓库根目录执行 `open Reader.xcodeproj`。本项目使用 Swift、SwiftUI、WebKit 和原生文本组件，开发环境为 Xcode 26.3。

1. 等待 Xcode 通过 Swift Package Manager 下载 [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 和 [Microsoft Speech SDK](https://github.com/microsoft/speech-sdk-spm)。当前锁定版本分别为 0.9.20 和 1.53.0。
2. 选择下表中的 Scheme 和运行设备，按 **⌘R** 启动。首次体验建议使用 Mac 或 iOS 18.5 及以上模拟器。
3. 在书架中导入自己的 EPUB 或 TXT 文件。只阅读本地书籍时无需配置 Azure。

| Scheme | 运行目标 | 部署版本 |
| --- | --- | --- |
| `Reader` | iPhone 或 iPad | 主应用 iOS 17.6，实时活动扩展 iOS 18.5 |
| `ReaderMac` | My Mac | macOS 15.0，测试目标 macOS 15.5 |

**真机签名** 需要在 Signing & Capabilities 中选择自己的开发团队，修改应用及扩展的 Bundle Identifier。iOS 主应用与扩展须使用相同的 App Group，并同步更新 [ReaderLiveActivityCoverStore.swift](Reader/ReaderLiveActivityCoverStore.swift) 中的 `appGroupIdentifier`。

## 配置朗读

在应用的 Azure 设置中填写 Speech 资源的密钥和对应区域，选择音色并试听。若试听失败，先核对资源区域与密钥是否匹配，再检查网络。

**隐私与费用**　密钥保存在本机钥匙串。在线合成会把待朗读文本发送给 Microsoft Azure，预取也可能提前发送后续段落。请求可能产生费用，请根据资源用量和书籍内容决定是否启用。

## 测试与目录

在 Xcode 中选择对应的 Scheme，按 **⌘U** 运行测试。测试涵盖 EPUB 解析与定位、文本编码、朗读缓存及播放连续性。

- [Reader](Reader) 和 [ReaderLiveActivityWidget](ReaderLiveActivityWidget) 包含 iOS 应用与实时活动扩展。
- [ReaderMac](ReaderMac) 包含 macOS 书架、阅读界面、搜索和朗读模块。
- [ReaderTests](ReaderTests) 与 [ReaderMacTests](ReaderMacTests) 包含单元和集成测试。界面测试位于 [ReaderUITests](ReaderUITests) 与 [ReaderMacUITests](ReaderMacUITests)。

公开仓库不包含个人书库或录制的语音样本。实书测试可通过环境变量 `READER_EPUB_FIXTURES` 指定样本目录，具体文件名见对应测试。音频回放测试从 `ReaderTests/Fixtures/` 读取 `AzureContinuitySample.cache` 和 `WiFi48kReplay.plist`。缺少对应样本时，相关测试会跳过。
