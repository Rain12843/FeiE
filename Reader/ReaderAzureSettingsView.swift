import SwiftUI

/// Credentials and diagnostics are scoped to the presented sheet's lifetime.
struct ReaderAzureSettingsView: View {
    @ObservedObject var speech: SpeechManager
    @ObservedObject var voicePreview: VoicePreviewer
    let speechRate: Double
    let voiceID: String
    @Environment(\.dismiss) private var dismiss
    @AppStorage("Reader.azurePCMRate") private var azurePCMRate = 24_000
    @StateObject private var settings = ReaderAzureSettingsModel()
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Azure Speech API Key", text: $settings.keyDraft)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("资源区域，例如 eastasia", text: $settings.regionDraft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    LabeledContent("音色数量", value: "11")
                } header: {
                    Text("Microsoft Azure Speech")
                } footer: {
                    Text("密钥按资源区域保存在本机 Keychain。区域须与 Azure Speech 资源一致；保存配置会停止当前朗读。")
                }
                if !settings.error.isEmpty {
                    Text(settings.error).foregroundStyle(.red)
                }
                Section {
                    Button {
                        settings.testConnection()
                    } label: {
                        HStack {
                            Label("测试 Azure 连接", systemImage: "network")
                            Spacer()
                            if settings.testing { ProgressView() }
                        }
                    }
                    .disabled(settings.testing || settings.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !settings.result.isEmpty {
                        Text(settings.result)
                            .font(.footnote)
                            .foregroundStyle(settings.result.contains("成功") ? .green : .orange)
                            .textSelection(.enabled)
                    }
                } footer: {
                    Text("测试实际 Azure 鉴权与 MP3 合成，不会存储或显示密钥，但会消耗少量语音字符额度。")
                }
                Section {
                    Picker("Azure PCM 采样率", selection: $azurePCMRate) {
                        Text("24 kHz · 低带宽").tag(24_000)
                        Text("48 kHz · 高采样").tag(48_000)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: azurePCMRate) { oldValue, newValue in
                        guard oldValue != newValue else { return }
                        // Never decode 24-kHz data as 48 kHz or vice versa.
                        // Recreate the active player, but retain the current
                        // UTF-16 text position and pause state when available.
                        voicePreview.stop()
                        voicePreview.cancelPreviewDownloads()
                        if speech.isActive {
                            let position = speech.readingUTF16Position
                            let paused = speech.isPaused
                            if let position, speech.seek(toUTF16Position: position,
                                    rate: Float(min(1.5, max(1.0, speechRate))), voiceID: voiceID,
                                    startPaused: paused) {
                                // A fresh player will start with the new format.
                            } else {
                                speech.stop()
                            }
                        }
                        voicePreview.refreshCacheStatus()
                        settings.showStatus("已切换至 \(newValue / 1000) kHz；下一次在线合成将使用该格式。")
                    }
                    LabeledContent("当前格式", value: "\(azurePCMRate / 1000) kHz / 16-bit / 单声道")
                } header: {
                    Text("音频格式对照测试")
                } footer: {
                    Text("默认 24 kHz。两种采样率的正文与试听缓存相互隔离；切换时会重新开启正在进行的朗读。请在同一网络、同一音色和相同正文下分别测试首次在线播放，比较 ReaderAudio 日志的首包时间和缓冲耗尽次数。")
                }
                if AzureSpeechKeychain.load() != nil {
                    Section {
                        LabeledContent("音频缓存占用", value: ByteCountFormatter.string(fromByteCount: Int64(voicePreview.cachedAudioBytes), countStyle: .file))
                        LabeledContent("已缓存的音色试听", value: "\(voicePreview.cachedPreviewCount)/11")
                        if voicePreview.isDownloadingPreviews {
                            HStack {
                                ProgressView(value: Double(voicePreview.previewDownloadsCompleted), total: 11)
                                Text("\(voicePreview.previewDownloadsCompleted)/11")
                                    .font(.caption.monospacedDigit())
                                Button("取消") { voicePreview.cancelPreviewDownloads() }
                            }
                        } else {
                            Button {
                                voicePreview.downloadAllPreviews()
                            } label: {
                                Label("预下载全部 11 种音色试听", systemImage: "arrow.down.circle")
                            }
                            .disabled(voicePreview.cachedPreviewCount == MicrosoftVoices.all.count)
                        }
                        Button {
                            voicePreview.clearAudioCache()
                        } label: {
                            Label("清除试听与正文音频缓存", systemImage: "trash")
                        }
                    } header: {
                        Text("本地音频缓存")
                    } footer: {
                        Text("首次合成需要联网。正文音频缓存最多 64 MB、保留 3 天；音色试听最多 8 MB、保留 30 天。系统也可回收这些临时音频，清理不会删除图书或阅读进度。")
                    }
                    Section {
                        Button("删除本机 Azure 密钥", role: .destructive) {
                            AzureSpeechKeychain.delete()
                            settings.keyDraft = ""
                            voicePreview.refreshCacheStatus()
                        }
                    }
                }
            }
            .navigationTitle("Azure 语音配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        guard let region = ReaderAzureConfiguration.normalized(settings.regionDraft) else {
                            settings.error = "请填写有效的 Azure Speech 资源区域。"; return
                        }
                        if AzureSpeechKeychain.save(settings.keyDraft, region: region) {
                            // Stop old-scope requests before changing the shared configuration.
                            voicePreview.stop()
                            voicePreview.cancelPreviewDownloads()
                            speech.stop()
                            UserDefaults.standard.set(region, forKey: ReaderAzureConfiguration.preferenceKey)
                            settings.keyDraft = ""
                            voicePreview.refreshCacheStatus()
                            dismiss()
                        } else {
                            settings.error = "密钥保存失败，请确认已经完整粘贴。"
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(settings.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onDisappear {
                settings.close()
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            settings.regionDraft = ReaderAzureConfiguration.region
            settings.keyDraft = AzureSpeechKeychain.load(region: settings.regionDraft) ?? ""
            voicePreview.refreshCacheStatus()
        }
    }

}
