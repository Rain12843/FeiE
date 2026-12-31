import Foundation
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// 「原书版式」预览：保留 EPUB 的 XHTML、CSS、图像、SVG、表格、MathML 与 writing-mode。
/// 与文本朗读引擎严格隔离；复杂固定版式、DRM 和交互式脚本不在当前支持范围。
struct PublisherEPUBPackage {
    let resources: MacEPUBResources
    let root: URL
    let spine: [URL]

    let spineHrefs: [String]
    private let chapterByHref: [String: Int]
    private let rootPrefix: String

    init(resources: MacEPUBResources, root: URL, spine: [URL]) {
        self.resources = resources
        self.root = root
        self.spine = spine
        let prefix = root.standardizedFileURL.path + "/"
        rootPrefix = prefix
        // Prepared once off the main thread. URL standardization can access the
        // filesystem, so it must not run for every spine item during View.body.
        spineHrefs = spine.map { file in
            let path = file.standardizedFileURL.path
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : ""
        }
        var index: [String: Int] = [:]
        for (position, href) in spineHrefs.enumerated() where !href.isEmpty {
            let key = href.lowercased()
            if index[key] == nil { index[key] = position }
        }
        chapterByHref = index
    }

    func href(for file: URL) -> String {
        let path = file.standardizedFileURL.path
        return path.hasPrefix(rootPrefix) ? String(path.dropFirst(rootPrefix.count)) : ""
    }

    func chapterIndex(forHref href: String) -> Int? {
        chapterByHref[href.lowercased()]
    }

    func chapterIndex(for locator: ReaderEPUBLocator) -> Int {
        chapterIndex(forHref: locator.spineHref)
            ?? min(max(0, locator.spineIndex), max(0, spine.count - 1))
    }

    static func prepare(_ source: URL) throws -> Self {
        let resources = try MacEPUBResources.acquire(source)
        let fm = FileManager.default
        let root = try resources.publisherRoot { bytes in
            var html = try TextEncodingDetector.decode(bytes).text
            if html.hasPrefix("\u{FEFF}") { html.removeFirst() }
            html = html.replacingOccurrences(of: #"<\?xml[^>]*\?>"#, with: "", options: .regularExpression)
            html = html.replacingOccurrences(
                of: #"(?i)(<meta\b[^>]*\bcharset\s*=\s*["']?)[^\s"'/>;]+"#,
                with: "$1utf-8", options: .regularExpression)
            let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline' data:; font-src 'self' data:; media-src 'self' data:;\" />"
            // .html EPUB pages often declare encoding only in the XML prolog.
            // Once that prolog is removed, WebKit otherwise guesses a legacy encoding.
            let metadata = "<meta charset=\"utf-8\" />" + csp
            if let range = html.range(of: "<head\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
                html.insert(contentsOf: metadata, at: range.upperBound)
            } else if let range = html.range(of: "<html[^>]*>", options: [.regularExpression, .caseInsensitive]) {
                html.insert(contentsOf: "<head>\(metadata)</head>", at: range.upperBound)
            } else {
                throw EPUBParserFormatError.missingPackage
            }
            // BOM also makes UTF-8 unambiguous when a long publisher preamble puts
            // the head beyond the browser's early charset-sniffing window.
            return Data([0xEF, 0xBB, 0xBF]) + Data(html.utf8)
        }
        let reader = PublisherEPUBXML()
        let actualPaths = Dictionary(uniqueKeysWithValues: resources.paths.map { ($0.lowercased(), $0) })
        func actual(_ href: String, parent: String = "") -> String? {
            guard let path = EPUBResourceBudget.resourcePath(href, relativeTo: parent) else { return nil }
            return actualPaths[path.lowercased()]
        }
        let containerURL = root.appendingPathComponent(actual("META-INF/container.xml") ?? "META-INF/container.xml")
        var opfPath = ""
        if fm.fileExists(atPath: containerURL.path) {
            reader.parse(containerURL)
            opfPath = reader.rootFile
        }
        if opfPath.isEmpty {
            opfPath = resources.paths.first(where: { $0.lowercased().hasSuffix(".opf") }) ?? ""
        }
        guard let path = actual(opfPath) else { throw EPUBParserFormatError.missingPackage }
        opfPath = path
        let opf = root.appendingPathComponent(opfPath).standardizedFileURL
        guard opf.path.hasPrefix(root.standardizedFileURL.path + "/"), fm.fileExists(atPath: opf.path) else {
            throw EPUBParserFormatError.missingPackage
        }
        reader.resetManifest()
        reader.parse(opf)
        let spine = try reader.spine.compactMap { identifier -> URL? in
            guard let href = reader.manifest[identifier] else { return nil }
            guard let decoded = EPUBResourceBudget.resourcePath(href, relativeTo: (opfPath as NSString).deletingLastPathComponent) else {
                throw EPUBResourceBudget.BudgetError.unsafePath
            }
            guard ["xhtml", "html", "htm"].contains((decoded as NSString).pathExtension.lowercased()) else { return nil }
            guard let real = actual(decoded) else { throw EPUBParserFormatError.missingPackage }
            let url = root.appendingPathComponent(real)
            return url
        }
        guard !spine.isEmpty else { throw EPUBParserFormatError.missingPackage }
        return PublisherEPUBPackage(resources: resources, root: root, spine: spine)
    }
}

private enum EPUBParserFormatError: LocalizedError {
    case missingPackage
    var errorDescription: String? { "EPUB 未找到有效的出版方 XHTML 阅读顺序" }
}

private final class PublisherEPUBXML: NSObject, XMLParserDelegate {
    var rootFile = ""
    var manifest: [String: String] = [:]
    var spine: [String] = []
    func resetManifest() { manifest = [:]; spine = [] }
    func parse(_ url: URL) {
        guard let parser = XMLParser(contentsOf: url) else { return }
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        _ = parser.parse()
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "rootfile": if let path = attributes["full-path"] { rootFile = path }
        case "item":
            if let id = attributes["id"], let href = attributes["href"] { manifest[id] = href }
        case "itemref": if let id = attributes["idref"] { spine.append(id) }
        default: break
        }
    }
}

/// 将原书版式的可见 DOM 文本坐标映射到共享 EPUB locator；不执行出版方脚本。
private struct PublisherWebView: View {
    let file: URL
    let root: URL
    let anchor: ReaderEPUBLocator?
    let spoken: ReaderEPUBLocator?
    let spokenLength: Int?
    let fontScale: CGFloat
    let darkMode: Bool
    let onAnchor: (URL, String, String, String, Double, String?, Int?, Bool) -> Void
    let onNavigate: (URL) -> Bool
    let onManualScroll: () -> Void
    let followsSpeech: Bool
    var navigationID: UUID? = nil
    var body: some View {
        PublisherWebViewRepresentable(file: file, root: root, anchor: anchor,
                                      spoken: spoken, spokenLength: spokenLength,
                                      fontScale: fontScale, darkMode: darkMode, onAnchor: onAnchor, onNavigate: onNavigate,
                                      onManualScroll: onManualScroll, followsSpeech: followsSpeech, navigationID: navigationID)
            .background(darkMode ? Color(red: 0.145, green: 0.149, blue: 0.161) : .white)
    }
}

/// 使用隔离内容世界注入 Reader 自己的定位脚本。EPUB 页面的其他 JS 仍被 CSP 禁止。
/// 保留原书 DOM，朗读段落通过独立、不可交互的覆盖层绘制。
enum PublisherAnchorScript {
    static let source = #"""
    (() => {
      if (window.__readerAnchor) return;
      let suppress = 0, timer = null;
      const blocked = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'MATH', 'TEMPLATE']);
      const nodes = () => {
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const list = [];
        while (walker.nextNode()) {
          const node = walker.currentNode, parent = node.parentElement;
          if (parent && node.nodeValue?.length && !parent.closest('script,style,noscript,svg,math,template,figure,figcaption,picture,canvas,video,audio,[aria-hidden="true"]'))
            list.push(node);
        }
        return list;
      };
      // DOM path 可以精确定位一个 XHTML 文本节点，不受同名短句重复影响。
      const pathFor = (node) => {
        let current = node, parts = [];
        while (current && current !== document.body && parts.length < 100) {
          const parent = current.parentNode;
          if (!parent) return '';
          parts.push(Array.prototype.indexOf.call(parent.childNodes, current));
          current = parent;
        }
        return current === document.body ? parts.reverse().join('.') : '';
      };
      const atPath = (path) => {
        if (!path || !/^\d+(\.\d+)*$/.test(path)) return null;
        let node = document.body;
        for (const part of path.split('.')) {
          const idx = Number(part);
          if (idx >= node.childNodes.length) return null;
          node = node.childNodes[idx];
        }
        return node?.nodeType === Node.TEXT_NODE ? node : null;
      };
      // 搜索跨 strong/em/span 等多个 DOM 文本节点的引文，而不是只查单节点。
      let cachedIndex = null;
      const flatIndex = () => {
        if (cachedIndex) return cachedIndex;
        const index = [], ns = nodes();
        let count = 0, value = '';
        for (const node of ns) {
          const str = node.nodeValue || '';
          if (count + str.length > 2000000 || index.length >= 20000) break;
          index.push({node, start: count, end: count + str.length});
          value += str; count += str.length;
        }
        cachedIndex = {index, value};
        return cachedIndex;
      };
      const rangeAt = (data, begin, finish) => {
        const {index} = data;
        if (!index.length) return null;
        const locate = (position) => {
          let lo = 0, hi = index.length;
          while (lo < hi) { const m = (lo + hi) >> 1;
            if (index[m].end <= position) lo = m + 1; else hi = m; }
          return index[Math.min(lo, index.length - 1)];
        };
        const a = locate(begin), b = locate(Math.max(begin, finish - 1));
        if (!a || !b) return null;
        const result = document.createRange();
        result.setStart(a.node, Math.max(0, Math.min(a.node.length, begin - a.start)));
        result.setEnd(b.node, Math.max(0, Math.min(b.node.length, finish - b.start)));
        return result;
      };
      let spokenRevision = 0;
      let activeSpeechRange = null, activeWordRange = null, speechOverlay = null, paintFrame = 0;
      let speechColor = 'rgba(245,189,38,.32)';
      const paintSpeech = () => {
        paintFrame = 0;
        speechOverlay?.remove();
        speechOverlay = null;
        if (!activeSpeechRange || !activeSpeechRange.startContainer.isConnected) return;
        const layer = document.createElement('div');
        layer.id = 'reader-speech-overlay';
        layer.setAttribute('aria-hidden','true');
        // Keep marks in document coordinates so WebKit scrolls them with the text,
        // including compositor frames before the scroll/animation callbacks run.
        layer.style.cssText = 'all:initial!important;position:absolute!important;left:0!important;top:0!important;width:0!important;height:0!important;pointer-events:none!important;z-index:2147483646!important;overflow:visible!important;';
        document.documentElement.appendChild(layer);
        const origin = layer.getBoundingClientRect();
        const lines = [];
        for (const rect of activeSpeechRange.getClientRects()) {
          if (!rect.width || !rect.height || rect.bottom < 0 || rect.top > innerHeight) continue;
          const same = lines.find(r => Math.abs(r.top-rect.top)<1 && Math.abs(r.bottom-rect.bottom)<1 && rect.left<=r.right+1 && rect.right>=r.left-1);
          if (same) { same.left=Math.min(same.left,rect.left); same.right=Math.max(same.right,rect.right); }
          else lines.push({top:rect.top,bottom:rect.bottom,left:rect.left,right:rect.right});
        }
        for (const rect of lines) {
          const mark = document.createElement('div');
          mark.style.cssText = `all:initial!important;position:absolute!important;pointer-events:none!important;left:${rect.left-origin.left}px!important;top:${rect.top-origin.top}px!important;width:${rect.right-rect.left}px!important;height:${rect.bottom-rect.top}px!important;background:${speechColor}!important;`;
          layer.appendChild(mark);
        }
        speechOverlay = layer;
      };
      const scheduleSpeechPaint = () => {
        if (activeSpeechRange && !paintFrame) paintFrame = requestAnimationFrame(paintSpeech);
      };
      window.addEventListener('scroll',scheduleSpeechPaint,{passive:true});
      // Reflow follows the actual spoken word, never the start of its paragraph.
      // Read the live range after layout so a newer speech update always wins.
      const refreshSpeech = () => {
        if (activeWordRange?.startContainer.isConnected && followsSpeech) {
          const rect = activeWordRange.getBoundingClientRect();
          if (rect.bottom < 48 || rect.top > innerHeight - 60) {
            suppress = Date.now() + 950;
            window.scrollBy({top: rect.top - innerHeight*.28, behavior:'instant'});
          }
        }
        scheduleSpeechPaint();
      };
      window.addEventListener('resize',refreshSpeech);
      document.fonts?.ready.then(refreshSpeech);
      new ResizeObserver(refreshSpeech).observe(document.body);
      const clearHighlight = () => {
        window.CSS?.highlights?.delete('reader-spoken');
        cancelAnimationFrame(paintFrame); paintFrame=0;
        activeSpeechRange = null; activeWordRange = null;
        speechOverlay?.remove(); speechOverlay=null;
      };
      const paragraphRange = (range) => {
        const start = range.startContainer;
        let block = start.nodeType === Node.ELEMENT_NODE ? start : start.parentElement;
        const isBlock = node => node.matches('p,li,dt,dd,blockquote,h1,h2,h3,h4,h5,h6,pre,div,section,article') ||
          ['block','list-item','table-cell'].includes(getComputedStyle(node).display);
        while (block && block !== document.body && !isBlock(block)) block = block.parentElement;
        if (!block) return range;
        const whole = document.createRange();
        whole.selectNodeContents(block);
        // 部分 EPUB 使用一个大 div 加 br 分段。只扩展到当前段，不能染黄整章。
        for (const boundary of block.querySelectorAll('br,p,div,li,dt,dd,blockquote,h1,h2,h3,h4,h5,h6,section,article')) {
          if (boundary.contains(start)) continue;
          const relation = boundary.compareDocumentPosition(start);
          if (relation & Node.DOCUMENT_POSITION_FOLLOWING) whole.setStartAfter(boundary);
          else if (relation & Node.DOCUMENT_POSITION_PRECEDING) {
            whole.setEndBefore(boundary);
            break;
          }
        }
        return whole;
      };
      const highlightRange = (range, spokenLength) => {
        clearHighlight();
        activeWordRange = range;
        activeSpeechRange = paragraphRange(range);
        paintSpeech();
        return activeSpeechRange;
      };
      // 在隔离内容世界注入主题样式：不修改插图/SVG，仅覆盖书页、正文和链接颜色。
      // style 标签只创建一次；切换深浅主题不重新载入 EPUB 或影响阅读位置。
      const setTheme = (dark) => {
        const mode = dark ? 'dark' : 'light';
        if (document.documentElement.dataset.readerTheme === mode) return;
        document.documentElement.dataset.readerTheme = mode;
        let style = document.getElementById('reader-appearance-style');
        if (!style) {
          style = document.createElement('style');
          style.id = 'reader-appearance-style';
          (document.head || document.documentElement).appendChild(style);
        }
        const bg = dark ? '#252629' : '#ffffff';
        const text = dark ? '#e8e8e9' : '#1e1e1f';
        const link = dark ? '#85b7ff' : '#175bd4';
        const mark = dark ? 'rgba(255,198,64,.30)' : 'rgba(245,189,38,.32)';
        speechColor = mark; scheduleSpeechPaint();
        style.textContent = `:root{color-scheme:${mode} !important;}
          html,body{background-color:${bg} !important;color:${text} !important;}
          body :is(article,main,section,header,footer,div,p,blockquote,li,ul,ol,pre,
          h1,h2,h3,h4,h5,h6,table,thead,tbody,tfoot,tr,th,td,span){
          color:${text} !important;background-color:transparent !important;}
          body a,body a :is(span,em,strong){color:${link} !important;}
          ::highlight(reader-spoken){background-color:${mark};}
          ::selection{background-color:${mark};}`;
      };
      const position = (event, speak = false) => {
        if (!speak && Date.now() < suppress) return;
        const h = document.documentElement;
        const ratio = Math.max(0, Math.min(1, window.scrollY / Math.max(1, h.scrollHeight - innerHeight)));
        const x = event && typeof event.clientX === 'number' ? event.clientX : Math.min(innerWidth * .45, innerWidth - 12);
        const y = event && typeof event.clientY === 'number' ? event.clientY : Math.min(115, innerHeight * .3);
        // Native double-click selection already accounts for zoom and line layout.
        const selection = speak ? window.getSelection() : null;
        const selected = selection?.rangeCount && !selection.isCollapsed ? selection.getRangeAt(0) : null;
        const target = event?.target;
        const selectedHere = selected && target?.contains?.(selected.startContainer);
        let caret = selectedHere ? selected.cloneRange() : document.caretRangeFromPoint?.(x,y);
        if (speak && caret) {
          const paragraph = paragraphRange(caret);
          const first = nodes().find(node => paragraph.intersectsNode(node) && node.nodeValue?.trim());
          if (!first) return;
          const start = first === paragraph.startContainer ? paragraph.startOffset : 0;
          caret = document.createRange();
          caret.setStart(first,start); caret.collapse(true);
        }
        let n = caret?.startContainer, offset = caret?.startOffset || 0;
        if (!n || n.nodeType !== Node.TEXT_NODE || !n.nodeValue?.trim()) {
          if (speak) return;
          n = nodes().find(t => { const range = document.createRange();range.selectNodeContents(t);
            return Array.from(range.getClientRects()).some(rect => rect.bottom > 45 && rect.top < innerHeight); });
          offset = 0;
        }
        if (!n) return;
        const data = flatIndex();
        const item = data.index.find(entry => entry.node === n);
        if (speak) {
          const clickedBlock = event?.target?.closest?.('p,li,blockquote,h1,h2,h3,h4,h5,h6,pre');
          if (!item || (clickedBlock && !clickedBlock.contains(n))) return;
          // A caret after the last glyph still belongs to the clicked paragraph.
          offset = Math.min(offset, n.length - 1);
        }
        const index = item ? item.start + offset : 0;
        const value = data.value;
        window.webkit?.messageHandlers?.readerAnchor?.postMessage({
          documentURL: location.href, quote: value.substring(index,index+44),
          prefix: value.substring(Math.max(0,index-24),index),
          suffix: value.substring(index+44,index+68), ratio: speak ? index / Math.max(1,value.length) : ratio,
          path: pathFor(n), offset, action: speak ? 'speak' : 'position'
        });
      };
      let followsSpeech = true;
      const manualScroll = () => {
        followsSpeech = false;
        suppress = 0;
        window.webkit?.messageHandlers?.readerAnchor?.postMessage({action:'manualScroll',documentURL:location.href});
      };
      window.addEventListener('wheel',manualScroll,{passive:true});
      window.addEventListener('touchmove',manualScroll,{passive:true});
      window.addEventListener('keydown',event=>{
        if (['ArrowUp','ArrowDown','PageUp','PageDown','Home','End'].includes(event.key)) manualScroll();
      });
      // 滚动条拖动也属于手动浏览；普通正文点击不打断自动跟随。
      window.addEventListener('pointerdown',event=>{
        if (event.clientX >= document.documentElement.clientWidth) manualScroll();
      });
      const relocate = (quote, ratio, select, path, offset, spokenLength, prefix) => {
        if (!select || followsSpeech) suppress = Date.now() + 950;
        let range = null;
        const data = flatIndex();
        const compact = value => value.replace(/[\s\u200B\u00AD]/g, '');
        if (!data.normalized) {
          let value = '', offsets = [];
          for (let i = 0; i < data.value.length; i++) {
            if (compact(data.value[i])) { value += data.value[i]; offsets.push(i); }
          }
          data.normalized = {value, offsets};
        }
        const normalized = data.normalized, needle = compact(quote || '');
        const exact = atPath(path);
        const pathItem = exact && data.index.find(item => item.node === exact);
        const pathStart = pathItem && Number.isInteger(offset) && offset >= 0 && offset < exact.length
          ? pathItem.start + offset : null;
        const expected = pathStart ?? (Math.max(0, Math.min(1, ratio || 0)) * data.value.length);
        let best = null;
        if (needle) {
          const prior = compact(prefix || '');
          for (let hit = normalized.value.indexOf(needle); hit >= 0;
               hit = normalized.value.indexOf(needle, hit + Math.max(1, needle.length))) {
            const start = normalized.offsets[hit];
            let score = Math.abs(start - expected);
            if (prior && normalized.value.slice(Math.max(0, hit-prior.length), hit) === prior) score -= 100000;
            if (!best || score < best.score) best = {hit, start, score};
          }
          if (best) {
            // 先定位当前词，再单独扩展显示段落；避免合成片段跨段时一起染黄。
            const count = select ? compact((quote || '').slice(0, Math.max(1, spokenLength || 1))).length : needle.length;
            const end = normalized.offsets[Math.min(normalized.offsets.length - 1, best.hit + Math.max(1,count) - 1)] + 1;
            range = rangeAt(data, best.start, end);
          }
        }
        if (range) {
          if (select) {
            // 显示整段，但仍使用实际朗读词定位；超长段落也能跟随，手动滚动优先。
            highlightRange(range, spokenLength);
            const rect = range.getBoundingClientRect();
            if (followsSpeech && (rect.bottom < 48 || rect.top > innerHeight - 60))
              window.scrollBy({top: rect.top - innerHeight*.28, behavior:'instant'});
          } else {
            const rect = range.getBoundingClientRect();
            window.scrollBy({top: rect.top - innerHeight*.28, behavior:'instant'});
          }
          return true;
        }
        if (!select && typeof ratio === 'number')
          window.scrollTo({top:ratio * Math.max(0,document.documentElement.scrollHeight-innerHeight),behavior:'instant'});
        return false;
      };
      // 串行修订号：较早的异步 WebKit 请求不能在停止后重新染黄。
      const setSpeech = (quote, ratio, path, offset, length, revision, prefix) => {
        if (revision < spokenRevision) return;
        spokenRevision = revision;
        clearHighlight();
        if (quote) relocate(quote, ratio, true, path, offset, length, prefix);
      };
      const stopSpeech = (revision) => {
        if (revision < spokenRevision) return;
        spokenRevision = revision;
        clearHighlight();
      };
      window.__readerAnchor = {relocate,position,clearHighlight,setSpeech,stopSpeech,setTheme,
        speechRange: () => activeSpeechRange,
        refreshSpeech,
        setFollowing: value => { followsSpeech = value; }};
      window.addEventListener('hashchange',()=>{suppress=0;setTimeout(()=>position(),60);});
      window.addEventListener('scroll',()=>{clearTimeout(timer);timer=setTimeout(()=>position(),300);},{passive:true});
      document.addEventListener('mouseup',()=>{clearTimeout(timer);timer=setTimeout(()=>position(),200);});
      document.addEventListener('touchend',()=>{clearTimeout(timer);timer=setTimeout(()=>position(),240);});
      document.addEventListener('dblclick',(event)=>{
        if (event.target?.closest?.('a,button,input,textarea,select')) return;
        position(event,true);
      });
      // Double tap on a touch reader starts narration at the tapped passage.
      let lastTap = null;
      document.addEventListener('pointerup',(event)=>{
        if (event.pointerType !== 'touch' || event.target?.closest?.('a,button,input,textarea,select')) return;
        const now = Date.now();
        if (lastTap && now-lastTap.time < 360 && Math.abs(event.clientX-lastTap.x) < 24 &&
            Math.abs(event.clientY-lastTap.y) < 24) { lastTap = null; position(event,true); }
        else { lastTap = {time:now,x:event.clientX,y:event.clientY}; }
      });
      setTimeout(position,450);
    })();
    """#
}

private final class PublisherScriptReceiver: NSObject, WKScriptMessageHandler {
    weak var owner: PublisherWebCoordinator?
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "readerAnchor", message.frameInfo.isMainFrame,
              let data = message.body as? [String: Any],
              let rawURL = data["documentURL"] as? String, let url = URL(string: rawURL),
              let owner, owner.acceptsMessage(from: url) else { return }
        if data["action"] as? String == "manualScroll" {
            owner.onManualScroll?()
            return
        }
        owner.onAnchor?(url, data["quote"] as? String ?? "",
                          data["prefix"] as? String ?? "",
                          data["suffix"] as? String ?? "",
                          data["ratio"] as? Double ?? 0,
                          data["path"] as? String,
                          data["offset"] as? Int,
                          (data["action"] as? String) == "speak")
    }
}

final class PublisherWebCoordinator: NSObject, WKNavigationDelegate {
    private let receiver = PublisherScriptReceiver()
    var current: URL?
    var allowedRoot: URL?
    var pendingAnchor: ReaderEPUBLocator?
    var pendingSpoken: ReaderEPUBLocator?
    var pendingSpokenLength: Int?
    var lastAnchor: String = ""
    var lastSpoken: String = ""
    private var spokenRevision: Int = 0
    private var didApplyTheme: Bool?
    private var fontScale: CGFloat = 1
    var onAnchor: ((URL, String, String, String, Double, String?, Int?, Bool) -> Void)?
    var onNavigate: ((URL) -> Bool)?
    var onManualScroll: (() -> Void)?
    var followsSpeech = true
    private var lastFollowsSpeech: Bool?
    private var lastNavigationID: UUID?

    private func documentURL(_ url: URL) -> URL {
        URL(fileURLWithPath: url.path).standardizedFileURL
    }
    func acceptsMessage(from url: URL) -> Bool {
        url.isFileURL && current == documentURL(url)
    }
    override init() { super.init(); receiver.owner = self }

    func configure(_ config: WKWebViewConfiguration) {
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.addUserScript(WKUserScript(source: PublisherAnchorScript.source,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        config.userContentController.add(receiver, contentWorld: .defaultClient, name: "readerAnchor")
    }
    func update(view: WKWebView, file: URL, root: URL,
                anchor: ReaderEPUBLocator?, spoken: ReaderEPUBLocator?,
                spokenLength: Int?, fontScale: CGFloat, darkMode: Bool, navigationID: UUID? = nil) {
        if lastNavigationID != navigationID {
            lastNavigationID = navigationID
            lastAnchor = ""
        }
        let nextScale = min(1.6, max(0.75, fontScale))
        if abs(nextScale - self.fontScale) > 0.005 {
            self.fontScale = nextScale
            applyScale(view)
        }
        allowedRoot = root.standardizedFileURL
        pendingAnchor = anchor
        pendingSpoken = spoken
        pendingSpokenLength = spokenLength
        if didApplyTheme != darkMode {
            didApplyTheme = darkMode
            applyTheme(view)
        }
        if current != documentURL(file) {
            current = documentURL(file)
            lastAnchor = ""; lastSpoken = ""
            lastFollowsSpeech = nil
            view.loadFileURL(file, allowingReadAccessTo: root)
        } else { navigate(view) }
    }
    private func applyTheme(_ view: WKWebView) {
        guard let dark = didApplyTheme else { return }
        #if os(macOS)
        view.underPageBackgroundColor = dark
            ? NSColor(calibratedRed: 0.145, green: 0.149, blue: 0.161, alpha: 1)
            : .white
        #endif
        view.evaluateJavaScript("window.__readerAnchor?.setTheme(\(dark ? "true" : "false"))",
            in: nil, in: .defaultClient, completionHandler: nil)
    }
    private func applyScale(_ view: WKWebView) {
        // Zoom the entire WebKit page, including the root-level highlight layer.
        // body-only CSS zoom gives text and overlay different coordinate spaces.
        view.pageZoom = fontScale
        view.evaluateJavaScript("requestAnimationFrame(()=>window.__readerAnchor?.refreshSpeech())",
            in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func navigate(_ view: WKWebView) {
        guard let url = view.url, acceptsMessage(from: url), !view.isLoading else { return }
        func encoded(_ locator: ReaderEPUBLocator) -> String {
            (try? JSONSerialization.data(withJSONObject: [locator.quote, locator.domPath ?? "", locator.prefix], options: []))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\",\"\"]"
        }
        if lastFollowsSpeech != followsSpeech {
            lastFollowsSpeech = followsSpeech
            view.evaluateJavaScript("window.__readerAnchor?.setFollowing(\(followsSpeech ? "true" : "false"))",
                in: nil, in: .defaultClient, completionHandler: nil)
        }
        if let anchor = pendingAnchor {
            let key = "\(anchor.spineHref):\(anchor.localUTF16)"
            if lastAnchor != key {
                lastAnchor = key
                let quote = encoded(anchor)
                let ratio = min(1, max(0, anchor.chapterProgress))
                view.evaluateJavaScript("window.__readerAnchor?.relocate(\(quote)[0],\(ratio),false,\(quote)[1],\(max(0, anchor.domOffset ?? 0)),0,\(quote)[2])",
                    in: nil, in: .defaultClient, completionHandler: nil)
            }
        }
        if let spoken = pendingSpoken {
            let key = "\(spoken.spineHref):\(spoken.localUTF16):\(pendingSpokenLength ?? 0)"
            if lastSpoken != key {
                lastSpoken = key
                spokenRevision += 1
                let quote = encoded(spoken)
                let ratio = min(1, max(0, spoken.chapterProgress))
                let length = min(2000, max(1, pendingSpokenLength ?? 200))
                view.evaluateJavaScript("window.__readerAnchor?.setSpeech(\(quote)[0],\(ratio),\(quote)[1],\(max(0, spoken.domOffset ?? 0)),\(length),\(spokenRevision),\(quote)[2])",
                    in: nil, in: .defaultClient, completionHandler: nil)
            }
        } else if lastSpoken != "<cleared>" {
            lastSpoken = "<cleared>"
            spokenRevision += 1
            view.evaluateJavaScript("window.__readerAnchor?.stopSpeech(\(spokenRevision))",
                in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url, acceptsMessage(from: url) else { return }
        // Only the currently requested document may consume pending anchors.
        lastAnchor = ""
        lastSpoken = ""
        lastFollowsSpeech = nil
        applyTheme(webView)
        applyScale(webView)
        navigate(webView)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url?.standardizedFileURL
        if let url, let allowedRoot, url.isFileURL,
           url.path.hasPrefix(allowedRoot.path + "/") {
            if navigationAction.navigationType == .linkActivated {
                guard navigationAction.targetFrame?.isMainFrame != false,
                      onNavigate?(url) == true else {
                    decisionHandler(.cancel); return
                }
                // SwiftUI now owns the destination chapter. Keep WebKit's fragment
                // navigation, but discard the old chapter's anchor and speech.
                current = documentURL(url)
                pendingAnchor = nil; pendingSpoken = nil; pendingSpokenLength = nil
                lastAnchor = ""; lastSpoken = ""
                webView.evaluateJavaScript("window.__readerAnchor?.clearHighlight()",
                    in: nil, in: .defaultClient, completionHandler: nil)
                if navigationAction.targetFrame == nil {
                    decisionHandler(.cancel)
                    webView.loadFileURL(url, allowingReadAccessTo: allowedRoot)
                    return
                }
            }
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}

#if os(iOS)
private struct PublisherWebViewRepresentable: UIViewRepresentable {
    let file: URL, root: URL
    let anchor: ReaderEPUBLocator?, spoken: ReaderEPUBLocator?
    let spokenLength: Int?
    let fontScale: CGFloat
    let darkMode: Bool
    let onAnchor: (URL, String, String, String, Double, String?, Int?, Bool) -> Void
    let onNavigate: (URL) -> Bool
    let onManualScroll: () -> Void
    let followsSpeech: Bool
    var navigationID: UUID? = nil
    func makeCoordinator() -> PublisherWebCoordinator { PublisherWebCoordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        context.coordinator.configure(config)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        updateUIView(view, context: context)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onAnchor = onAnchor
        context.coordinator.onNavigate = onNavigate
        context.coordinator.onManualScroll = onManualScroll
        context.coordinator.followsSpeech = followsSpeech
        context.coordinator.update(view: view, file: file, root: root, anchor: anchor,
                                   spoken: spoken, spokenLength: spokenLength,
                                   fontScale: fontScale, darkMode: darkMode, navigationID: navigationID)
    }
}
#elseif os(macOS)
private struct PublisherWebViewRepresentable: NSViewRepresentable {
    let file: URL, root: URL
    let anchor: ReaderEPUBLocator?, spoken: ReaderEPUBLocator?
    let spokenLength: Int?
    let fontScale: CGFloat
    let darkMode: Bool
    let onAnchor: (URL, String, String, String, Double, String?, Int?, Bool) -> Void
    let onNavigate: (URL) -> Bool
    let onManualScroll: () -> Void
    let followsSpeech: Bool
    var navigationID: UUID? = nil
    func makeCoordinator() -> PublisherWebCoordinator { PublisherWebCoordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        context.coordinator.configure(config)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        updateNSView(view, context: context)
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.onAnchor = onAnchor
        context.coordinator.onNavigate = onNavigate
        context.coordinator.onManualScroll = onManualScroll
        context.coordinator.followsSpeech = followsSpeech
        context.coordinator.update(view: view, file: file, root: root, anchor: anchor,
                                   spoken: spoken, spokenLength: spokenLength,
                                   fontScale: fontScale, darkMode: darkMode, navigationID: navigationID)
    }
}
#endif

/// 原书版式和 TTS 使用相同的全文偏移，DOM 引文是跨版式的稳定辅助锚点。
struct PublisherEPUBReaderView: View {
    let url: URL
    let title: String
    let document: EPUBParser.Document
    let initialOffset: Int
    let spokenOffset: Int?
    let onPositionChange: (Int) -> Void
    let onReturnToReader: (Int) -> Void
    let onSpeakAt: (Int) -> Void
    var embedded = false
    var loadingCover: NSImage? = nil
    var navigationOffset: Int? = nil
    var navigationID: UUID? = nil
    var fontScale: CGFloat = 1.0
    var spokenRangeLength: Int? = nil
    var spineCommand: MacEPUBPageCommand? = nil // macOS 左右悬浮翻页按钮
    var onLinkNavigation: () -> Void = {}
    var onManualScroll: () -> Void = {}
    var speechSessionID: UUID? = nil
    var onChapterNavigation: () -> Void = {}
    @State private var followsSpeech = true
    @State private var package: PublisherEPUBPackage?
    @State private var mapper: ReaderEPUBLocatorMapper?
    @State private var chapterIndex = 0
    @State private var readingOffset: Int?
    @State private var targetLocator: ReaderEPUBLocator?
    @State private var exactDOMLocator: ReaderEPUBLocator?
    @State private var bookmarkRevision = 0
    @State private var exactMatch = true
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemColorScheme
    // macOS 用户显式选择的主题优先；跟随系统时使用 SwiftUI 当前外观。
    #if os(macOS)
    @AppStorage("ReaderMac.epub.theme") private var macThemeRaw = "跟随系统"
    #endif
    private var isDarkTheme: Bool {
        #if os(macOS)
        if macThemeRaw == "深色" { return true }
        if macThemeRaw == "浅色" { return false }
        #endif
        return systemColorScheme == .dark
    }

    private func chapter(for locator: ReaderEPUBLocator, in package: PublisherEPUBPackage) -> Int {
        package.chapterIndex(for: locator)
    }
    private struct NavigationTarget: Equatable {
        let offset: Int?
        let id: UUID?
    }
    private var currentLocator: ReaderEPUBLocator? {
        if let exactDOMLocator, let readingOffset,
           abs(exactDOMLocator.flatUTF16 - readingOffset) <= 48 { return exactDOMLocator }
        return mapper.map { $0.locator(at: readingOffset ?? initialOffset) }
    }
    private var spokenLocator: ReaderEPUBLocator? {
        guard let spokenOffset, let mapper else { return nil }
        return mapper.locator(at: spokenOffset)
    }

    private func stepSpine(_ direction: Int) {
        guard let package, let mapper, !package.spine.isEmpty else { return }
        let next = min(max(0, chapterIndex + direction), package.spine.count - 1)
        guard next != chapterIndex else { return }
        followsSpeech = false
        onChapterNavigation()
        chapterIndex = next
        let href = package.spineHrefs[next]
        let indexedRange = mapper.document.spineRanges.indices.contains(next)
            ? mapper.document.spineRanges[next] : nil
        if let range = mapper.document.spineRanges.first(where: {
            $0.href.caseInsensitiveCompare(href) == .orderedSame
        }) ?? indexedRange {
            let offset = range.startUTF16
            readingOffset = offset
            exactDOMLocator = nil
            targetLocator = mapper.locator(at: offset)
            onPositionChange(offset)
        } else {
            targetLocator = nil
            exactDOMLocator = nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !embedded {
            HStack(spacing: 12) {
                if !embedded { Text(title).font(.headline).lineLimit(1) }
                Spacer(minLength: 4)
                if let package {
                    Button { stepSpine(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(chapterIndex == 0)
                    Text("\(chapterIndex + 1) / \(package.spine.count)").monospacedDigit().font(.caption)
                    Button { stepSpine(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(chapterIndex >= package.spine.count - 1)
                    Button { onSpeakAt(readingOffset ?? initialOffset) } label: { Label("从此处朗读", systemImage: "play.fill") }
                    Button {
                        guard let locator = currentLocator else { return }
                        ReaderEPUBBookmarkStore.toggle(locator)
                        bookmarkRevision += 1
                    } label: { Image(systemName: "bookmark") }
                    .help("添加或移除当前位置书签")
                    Menu("书签") {
                        if let mapper {
                            let saved = ReaderEPUBBookmarkStore.list(digest: mapper.digest)
                            if saved.isEmpty { Text("暂无书签") }
                            ForEach(saved.indices, id: \.self) { index in
                                Button(saved[index].quote.isEmpty ? "章节位置 \(index + 1)" : String(saved[index].quote.prefix(20))) {
                                    let result = mapper.resolve(saved[index])
                                    if let result {
                                        exactMatch = result.exact
                                        readingOffset = result.offset
                                        targetLocator = mapper.locator(at: result.offset)
                                        onPositionChange(result.offset)
                                        chapterIndex = chapter(for: mapper.locator(at: result.offset), in: package)
                                    }
                                }
                            }
                        }
                    }
                }
                if !embedded {
                    Button("返回朗读版") {
                        onReturnToReader(readingOffset ?? initialOffset)
                        dismiss()
                    }
                }
            }
            .padding(.horizontal, embedded ? 10 : 12)
            .padding(.vertical, 12)
            } // 嵌入 Mac 正文时不再显示第二排工具栏及其分隔线
            // 近似定位提示不应作为 VStack 子视图增减高度：
            // 否则正文鼠标点击引发 exactMatch 更新时 WKWebView 会上下抖动。
            if !embedded { Divider() }
            if let package, let mapper, package.spine.indices.contains(chapterIndex) {
                let file = package.spine[chapterIndex]
                let sameChapterAnchor = targetLocator.flatMap { chapter(for: $0, in: package) == chapterIndex ? $0 : nil }
                let sameChapterSpoken = spokenLocator.flatMap { chapter(for: $0, in: package) == chapterIndex ? $0 : nil }
                PublisherWebView(file: file, root: package.root,
                                 anchor: sameChapterAnchor, spoken: sameChapterSpoken,
                                 spokenLength: sameChapterSpoken == nil ? nil : spokenRangeLength ?? 1,
                                 fontScale: fontScale, darkMode: isDarkTheme, onAnchor: { source, quote, prefix, suffix, ratio, domPath, domOffset, speak in
                    let sourceHref = package.href(for: source)
                    guard let index = mapper.document.spineRanges.firstIndex(where: {
                        $0.href.caseInsensitiveCompare(sourceHref) == .orderedSame
                    }) else { return }
                    let range = mapper.document.spineRanges[index]
                    var loc = mapper.locator(at: range.startUTF16)
                    loc.quote = quote; loc.prefix = prefix; loc.suffix = suffix
                    loc.domPath = domPath; loc.domOffset = domOffset
                    loc.chapterProgress = ratio
                    loc.localUTF16 = Int(Double(range.lengthUTF16) * ratio)
                    loc.flatUTF16 = range.startUTF16 + loc.localUTF16
                    if let result = mapper.resolve(loc) {
                        // Passive DOM samples must not overwrite a precise position with
                        // a scroll-height estimate or produce a persistent false warning.
                        guard result.exact else {
                            if speak { exactMatch = false }
                            return
                        }
                        readingOffset = result.offset
                        exactMatch = result.exact
                        loc.flatUTF16 = result.offset
                        loc.localUTF16 = max(0, result.offset - range.startUTF16)
                        exactDOMLocator = loc
                        onPositionChange(result.offset)
                        ReaderEPUBLocationStore.save(loc)
                        if speak, let paragraph = ReaderParagraphRange.at(result.offset, in: mapper.document.text as NSString) {
                            onSpeakAt(paragraph.location)
                        }
                    }
                }, onNavigate: { destination in
                    let destinationHref = package.href(for: destination)
                    guard let next = package.chapterIndex(forHref: destinationHref),
                          let range = mapper.document.spineRanges.first(where: {
                        $0.href.caseInsensitiveCompare(destinationHref) == .orderedSame
                    }) else { return false }
                    followsSpeech = false
                    onLinkNavigation()
                    chapterIndex = next
                    targetLocator = nil
                    exactDOMLocator = nil
                    exactMatch = true
                    readingOffset = range.startUTF16
                    ReaderEPUBLocationStore.save(mapper.locator(at: range.startUTF16))
                    onPositionChange(range.startUTF16)
                    return true
                }, onManualScroll: {
                    followsSpeech = false
                    onManualScroll()
                }, followsSpeech: followsSpeech, navigationID: navigationID)
            } else if let failure {
                ContentUnavailableView("无法显示原书版式", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                MacBookLoadingView(title: title, cover: loadingCover)
            }
        }
        // 浮层提示不参与阅读区高度计算，也不抢占正文鼠标事件。
        .overlay(alignment: .top) {
            if !exactMatch {
                Text("该位置的正文未精确匹配，已定位到最接近的章节位置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .allowsHitTesting(false)
            }
        }
        .task(id: url) {
            package = nil
            mapper = nil
            failure = nil
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    let pack = try PublisherEPUBPackage.prepare(url)
                    return (pack, try ReaderEPUBLocatorMapper.digest(for: url))
                }.value
                if Task.isCancelled {
                    return
                }
                let mapping = ReaderEPUBLocatorMapper(document: document, digest: prepared.1)
                mapper = mapping
                package = prepared.0
                let storedDOM = ReaderEPUBLocationStore.latest(digest: mapping.digest)
                let storedOffset = storedDOM.flatMap { mapping.resolve($0)?.offset }
                // 阅读器提供的当前位置比旧书签更可信。若两者不同，不复用旧 DOM 节点路径。
                let start = initialOffset > 0 ? initialOffset : (storedOffset ?? initialOffset)
                readingOffset = start
                if let storedDOM, let storedOffset, abs(start - storedOffset) <= 48 {
                    targetLocator = storedDOM
                    exactDOMLocator = storedDOM
                } else {
                    targetLocator = mapping.locator(at: start)
                    exactDOMLocator = nil
                }
                chapterIndex = chapter(for: mapping.locator(at: start), in: prepared.0)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onChange(of: spineCommand?.id) { _, newCommandID in
            guard newCommandID != nil, let spineCommand else { return }
            stepSpine(spineCommand.direction)
        }
        .onChange(of: NavigationTarget(offset: navigationOffset, id: navigationID)) { _, request in
            guard let newPosition = request.offset, let mapper, let package else { return }
            followsSpeech = false
            let saved = ReaderEPUBLocationStore.latest(digest: mapper.digest)
            let accurate = saved.flatMap { locator -> ReaderEPUBLocator? in
                guard locator.domPath != nil,
                      abs(locator.flatUTF16 - newPosition) <= 48 else { return nil }
                return locator
            }
            let anchor = accurate ?? mapper.locator(at: newPosition)
            readingOffset = newPosition
            exactDOMLocator = nil
            targetLocator = anchor
            chapterIndex = chapter(for: anchor, in: package)
        }
        .onChange(of: speechSessionID) { _, _ in followsSpeech = true }
        .onChange(of: spokenOffset) { _, newPosition in
            guard followsSpeech, let newPosition, let mapper, let package else { return }
            chapterIndex = chapter(for: mapper.locator(at: newPosition), in: package)
        }
        .onDisappear {
            if let mapper {
                ReaderEPUBLocationStore.save(currentLocator ?? mapper.locator(at: readingOffset ?? initialOffset))
            }
            package = nil
        }
    }
}
