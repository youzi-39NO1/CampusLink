import AppKit
import SwiftUI

/// AppKit owns selection and scrolling, so log updates do not rebuild one large
/// selectable SwiftUI Text inside an unbounded scroll view.
@MainActor
struct LogTextView: NSViewRepresentable {
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = NSColor(red: 0.10, green: 0.18, blue: 0.16, alpha: 1)

        let textView = NSTextView(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textColor = NSColor(red: 0.76, green: 0.85, blue: 0.79, alpha: 1)
        textView.backgroundColor = scrollView.backgroundColor
        textView.textContainerInset = NSSize(width: 18, height: 18)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = textView.maxSize
        textView.setAccessibilityLabel("运行日志")
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.update(text, in: textView, scrollView: scrollView)
    }

    @MainActor
    final class Coordinator {
        private var displayedText = ""

        func update(_ updatedText: String, in textView: NSTextView, scrollView: NSScrollView) {
            guard displayedText != updatedText, let storage = textView.textStorage else { return }
            let old = Array(displayedText.utf16), new = Array(updatedText.utf16)
            var prefix = 0
            while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
            // Keep replacement ranges at Unicode scalar boundaries.
            if prefix > 0, (0xD800...0xDBFF).contains(old[prefix - 1]) { prefix -= 1 }
            var suffix = 0
            while suffix < min(old.count - prefix, new.count - prefix),
                  old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
            if suffix > 0, (0xDC00...0xDFFF).contains(old[old.count - suffix]) { suffix -= 1 }

            let previousOrigin = scrollView.contentView.bounds.origin
            let visibleBottom = scrollView.documentVisibleRect.maxY
            let followsEnd = old.isEmpty || visibleBottom >= textView.bounds.maxY - 3
            let replacement = (updatedText as NSString).substring(with:
                NSRange(location: prefix, length: new.count - prefix - suffix))
            storage.replaceCharacters(in: NSRange(location: prefix, length: old.count - prefix - suffix), with: replacement)
            textView.didChangeText()
            displayedText = updatedText

            if followsEnd {
                textView.scrollRangeToVisible(NSRange(location: new.count, length: 0))
            } else {
                // A reader inspecting earlier lines keeps control of scrolling.
                let viewport = scrollView.contentView.bounds.size
                let origin = NSPoint(x: min(previousOrigin.x, max(0, textView.bounds.width - viewport.width)),
                                     y: min(previousOrigin.y, max(0, textView.bounds.height - viewport.height)))
                scrollView.contentView.scroll(to: origin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }
}
