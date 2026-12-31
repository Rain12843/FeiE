import SwiftUI

/// Appearance controls receive bindings, not the reader navigation/session state.
struct ReaderAppearanceSettingsView: View {
    @Binding var theme: String
    @Binding var pageEffectRaw: String
    @Binding var fontSize: Double
    let fileType: String
    let isVeryLargeTXT: Bool
    let effectiveDark: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("主题")
                .font(.headline)
            Picker("主题", selection: $theme) {
                Text("浅色").tag("light")
                Text("深色").tag("dark")
                Text("跟随系统").tag("system")
            }
            .pickerStyle(.segmented)

            Text("效果")
                .font(.headline)
            
            if isVeryLargeTXT && fileType != "epub" {
                Text("超长 TXT 已启用分窗滚动阅读，避免生成海量分页导致卡顿。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("效果", selection: $pageEffectRaw) {
                    Text("滑动").tag(ReaderPageEffect.slide.rawValue)
                    Text("淡入淡出").tag(ReaderPageEffect.fade.rawValue)
                    Text("滚动").tag(ReaderPageEffect.scroll.rawValue)
                }
                .pickerStyle(.segmented)
            }

            Text("字体")
                .font(.headline)
            if fileType == "pdf" {
                Text("PDF 保留页面原有字号，可在页面上缩放")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                // 滑块内部独立管理实时预览，仅松手时写入字号。
                FontCapsuleSlider(value: $fontSize)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .presentationDetents([.height(fileType == "pdf" ? 300 : 312)])
        .presentationDragIndicator(.visible)
        // 与正文统一取 ReaderView 的最终主题；不要在跟随系统时让 Sheet 自行解析 nil。
        // 否则切换主题的瞬间，弹窗可能先变深色、正文却仍是浅色。
        .environment(\.colorScheme, effectiveDark ? .dark : .light)
        .preferredColorScheme(effectiveDark ? .dark : .light)
    }

}
