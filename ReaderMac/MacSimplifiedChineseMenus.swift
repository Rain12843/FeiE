import AppKit

/// Fallback for system/WebKit menus created or rebuilt after SwiftUI's scene setup.
/// Only known UI labels are translated; actions, shortcuts, selection text and book titles stay intact.
@MainActor enum MacSimplifiedChineseMenus {
    private static var translating = false
    private static let labels: [String: String] = [
        "ReaderMac": "FeiE", "File": "文件", "Edit": "编辑", "View": "显示", "Window": "窗口", "Help": "帮助",
        "About FeiE": "关于 FeiE", "Quit FeiE": "退出 FeiE", "Hide FeiE": "隐藏 FeiE",
        "About ReaderMac": "关于 FeiE", "About Reader": "关于 FeiE", "About 阅读": "关于 FeiE",
        "Quit ReaderMac": "退出 FeiE", "Quit Reader": "退出 FeiE", "Quit 阅读": "退出 FeiE",
        "Hide ReaderMac": "隐藏 FeiE", "Hide Reader": "隐藏 FeiE", "Hide 阅读": "隐藏 FeiE",
        "Hide Others": "隐藏其他", "Show All": "全部显示", "Services": "服务", "Speech": "朗读", "Format": "格式",
        "New": "新建", "New Window": "新建窗口", "Open…": "打开…", "Open...": "打开…", "Open Recent": "最近打开",
        "Clear Menu": "清除菜单", "Close Window": "关闭窗口", "Close": "关闭", "Save": "保存", "Save As…": "另存为…",
        "Undo": "撤销", "Redo": "重做", "Undo Typing": "撤销键入", "Redo Typing": "重做键入",
        "Cut": "剪切", "Copy": "复制", "Paste": "粘贴", "Delete": "删除", "Select All": "全选",
        "Paste and Match Style": "粘贴并匹配样式", "Find": "查找", "Find…": "查找…", "Find Next": "查找下一个",
        "Find Previous": "查找上一个", "Use Selection for Find": "使用所选内容查找", "Jump to Selection": "跳到所选内容",
        "Minimize": "最小化", "Zoom": "缩放", "Enter Full Screen": "进入全屏幕", "Exit Full Screen": "退出全屏幕",
        "Bring All to Front": "全部置于前台", "Show Toolbar": "显示工具栏", "Hide Toolbar": "隐藏工具栏",
        "Customize Toolbar…": "自定工具栏…", "Settings…": "设置…", "Preferences…": "偏好设置…",
        "Show Sidebar": "显示侧边栏", "Hide Sidebar": "隐藏侧边栏", "Toggle Sidebar": "切换侧边栏",
        "Show Tab Bar": "显示标签栏", "Hide Tab Bar": "隐藏标签栏", "Show All Tabs": "显示所有标签页",
        "Merge All Windows": "合并所有窗口", "Move Tab to New Window": "将标签页移到新窗口",
        "Show Previous Tab": "显示上一个标签页", "Show Next Tab": "显示下一个标签页",
        "Start Speaking": "开始朗读", "Stop Speaking": "停止朗读", "Share…": "共享…", "Share...": "共享…",
        "Search with Bing": "使用必应搜索", "Search with Google": "使用谷歌搜索", "Search the Web": "搜索网页",
        "Copy Link with Highlight": "复制带高亮的链接", "Copy Link": "复制链接", "Copy Image": "复制图像",
        "Open Link": "打开链接", "Open Link in New Window": "在新窗口中打开链接",
        "Look Up": "查询", "Translate": "翻译", "Spelling and Grammar": "拼写和语法", "Substitutions": "替换",
        "Transformations": "转换", "Make Upper Case": "转换为大写", "Make Lower Case": "转换为小写",
        "Capitalize": "首字母大写", "Show Spelling and Grammar": "显示拼写和语法", "Check Document Now": "立即检查文稿",
        "Check Spelling While Typing": "键入时检查拼写", "Check Grammar With Spelling": "随拼写检查语法",
        "Correct Spelling Automatically": "自动纠正拼写", "Smart Quotes": "智能引号", "Smart Dashes": "智能破折号",
        "Smart Links": "智能链接", "Text Replacement": "文本替换", "Show Substitutions": "显示替换",
        "Writing Direction": "书写方向", "Default": "默认", "Left to Right": "从左到右", "Right to Left": "从右到左",
        "Emoji & Symbols": "表情与符号", "Start Dictation…": "开始听写…", "Print…": "打印…", "Page Setup…": "页面设置…",
        "檔案": "文件", "編輯": "编辑", "顯示": "显示", "視窗": "窗口", "輔助說明": "帮助",
        "拷贝": "复制", "拷貝": "复制", "貼上": "粘贴", "全選": "全选"
    ]
    static func translatedTitle(_ title: String) -> String {
        if let label = labels[title] { return label }
        // Keep selected source text verbatim (including traditional Chinese or English).
        for (prefix, replacement) in [("Look Up ", "查询 "), ("Translate ", "翻译 ")] {
            if title.hasPrefix(prefix) { return replacement + title.dropFirst(prefix.count) }
        }
        return title
    }
    static func translate(_ menu: NSMenu) {
        guard !translating else { return }
        translating = true
        defer { translating = false }
        func visit(_ menu: NSMenu) {
            for item in menu.items {
                let title = translatedTitle(item.title)
                if title != item.title { item.title = title }
                if let submenu = item.submenu { visit(submenu) }
            }
        }
        visit(menu)
    }
}
