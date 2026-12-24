import QtQuick

// Plain text cut to `maximumLineCount` lines with "…" right after the last
// letter. Qt's own elision can cut just after a space, which leaves the dots
// floating away from the word ("Hombre …"), so the cut is made here.
Text {
    id: root

    // The whole text; `text` holds what fits.
    property string fullText: ""

    maximumLineCount: 1
    wrapMode: Text.Wrap
    textFormat: Text.PlainText
    // Only a fallback: the text set below already fits.
    elide: Text.ElideRight

    onFullTextChanged: fit()
    onWidthChanged: fit()
    onFontChanged: fit()
    onMaximumLineCountChanged: fit()
    Component.onCompleted: fit()

    // Same layout without a line limit, to count the lines a text needs.
    Text {
        id: probe
        visible: false
        width: root.width
        font: root.font
        wrapMode: root.wrapMode
        textFormat: Text.PlainText
    }

    function fits(candidate) {
        probe.text = candidate
        return probe.lineCount <= maximumLineCount
    }
    // The first `length` characters, without trailing spaces, separators or
    // half an emoji, plus the dots.
    function cut(length) {
        return fullText.slice(0, length).replace(/[\uD800-\uDBFF]$/, "").replace(/[\s,;:.\-–—|·]+$/, "") + "…"
    }
    function fit() {
        if (width <= 0 || fits(fullText)) {
            text = fullText
            return
        }
        // Longest cut that fits, by halving.
        var low = 0, high = fullText.length
        while (high - low > 1) {
            var middle = (low + high) >> 1
            if (fits(cut(middle))) low = middle
            else high = middle
        }
        text = cut(low)
    }
}
