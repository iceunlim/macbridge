import Foundation

/// 从短信正文提取验证码。
/// 先尝试用户自定义正则，再用关键词附近的候选；多个候选时选离关键词最近的，距离相同则优先关键词后面的那个。
/// 年份、金额、手机号、卡号尾号、订单号和退订指令中的数字不作为验证码。
/// 客服短号不写死在源码里，只排除 `excludedNumbers` 里用户配置的号码。
public enum OTPExtractor {
    /// 关键词与候选之间允许的最大间隔，按 UTF-16 码元计。
    private static let maxKeywordGap = 32

    /// 简体核心词。长短语放在同一组里，匹配从左向右，先命中的短语决定距离。
    private static let simplifiedKeywords = "验证码|动态码|校验码|安全码|口令|动态密码|交易码|授权码"

    /// 繁体核心词。安全码等与简体同形的词已在简体组里。
    private static let traditionalKeywords = "驗證碼|動態碼|校驗碼|動態密碼"

    /// 英文核心词带字母数字边界，避免命中 encode、shopping 等普通单词。
    private static let englishKeywords = "(?<![A-Za-z0-9])(?:verification code|passcode|otp|pin|code)(?![A-Za-z0-9])"

    private static let replyPrefixes = ["回复", "回覆", "回復"]
    private static let tailMarkers = ["尾号", "末四位", "末4位", "后四位", "后4位", "ending in"]
    private static let orderMarkers = ["订单号", "运单号", "单号", "order", "no."]
    private static let amountUnits = ["元", "圆", "块", "USD", "RMB", "CNY"]

    private static let googleRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])G-([0-9]{4,8})(?![0-9])"#)
    }()

    private static let separatedRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?<![0-9])([0-9]{3,4})(?: |-)([0-9]{3,4})(?![0-9])"#)
    }()

    private static let digitRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?<![0-9])([0-9]{4,8})(?![0-9])"#)
    }()

    private static let alnumRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])([A-Z0-9]{5,8})(?![A-Za-z0-9])"#)
    }()

    private static let defaultKeywordRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: keywordPattern(extraKeywords: nil), options: [.caseInsensitive])
    }()

    /// 自定义正则优先；没有命中时再按关键词提取。
    /// 非法的自定义正则会被跳过。`keywords` 为 nil 时只用内置核心词；非 nil 时把用户词追加到核心词后面。
    public static func extract(
        from text: String,
        keywords: [String]? = nil,
        patterns: [String] = [],
        excludedNumbers: [String] = []
    ) -> String? {
        guard !text.isEmpty else { return nil }
        if let custom = firstCustomMatch(in: text, patterns: patterns) {
            return custom
        }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let keywordHits = keywordRanges(in: text, range: full, extraKeywords: keywords, ns: ns)
        guard !keywordHits.isEmpty else { return nil }
        let excluded = Set(excludedNumbers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let candidates = collectCandidates(in: text, ns: ns, range: full, excluded: excluded)
        return bestCode(among: candidates, keywords: keywordHits)
    }

    private struct Candidate {
        var code: String
        var range: NSRange
    }

    private struct Score {
        var gap: Int
        var afterKeyword: Bool

        func isBetter(than other: Self) -> Bool {
            if gap != other.gap {
                return gap < other.gap
            }
            return afterKeyword && !other.afterKeyword
        }
    }

    private static func firstCustomMatch(in text: String, patterns: [String]) -> String? {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        for pattern in patterns {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let regex = try? NSRegularExpression(pattern: trimmed) else { continue }
            guard let match = regex.firstMatch(in: text, options: [], range: full) else { continue }
            let group = match.numberOfRanges > 1 ? match.range(at: 1) : NSRange(location: NSNotFound, length: 0)
            let chosen = group.location != NSNotFound && group.length > 0 ? group : match.range
            guard let value = substring(ns, chosen) else { continue }
            let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !code.isEmpty {
                return code
            }
        }
        return nil
    }

    private static func keywordPattern(extraKeywords: [String]?) -> String {
        var parts = [simplifiedKeywords, traditionalKeywords, englishKeywords]
        let customs = (extraKeywords ?? []).compactMap { keyword -> String? in
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return escapedCustomKeyword(trimmed)
        }
        parts.append(contentsOf: customs)
        return "(?:\(parts.joined(separator: "|")))"
    }

    /// 纯 ASCII 词补上边界，避免用户关键词嵌进更长的英文单词；其余按字面匹配。
    private static func escapedCustomKeyword(_ keyword: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: keyword)
        guard keyword.unicodeScalars.allSatisfy(\.isASCII),
              let first = keyword.unicodeScalars.first,
              let last = keyword.unicodeScalars.last,
              CharacterSet.alphanumerics.contains(first),
              CharacterSet.alphanumerics.contains(last) else {
            return escaped
        }
        return "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])"
    }

    private static func keywordRanges(
        in text: String,
        range: NSRange,
        extraKeywords: [String]?,
        ns: NSString
    ) -> [NSRange] {
        let regex = keywordRegex(extraKeywords: extraKeywords)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            let found = match.range
            guard found.length > 0, !isReplyTriggered(found, in: ns) else { return nil }
            return found
        }
    }

    private static func keywordRegex(extraKeywords: [String]?) -> NSRegularExpression {
        let extras = (extraKeywords ?? []).contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard extras else { return defaultKeywordRegex }
        return (try? NSRegularExpression(pattern: keywordPattern(extraKeywords: extraKeywords), options: [.caseInsensitive]))
            ?? defaultKeywordRegex
    }

    /// “回复确认码”这类退订话术紧贴在关键词前时，不当作验证码关键词。
    private static func isReplyTriggered(_ range: NSRange, in text: NSString) -> Bool {
        guard range.location >= 2 else { return false }
        let prefix = text.substring(with: NSRange(location: range.location - 2, length: 2))
        return replyPrefixes.contains(prefix)
    }

    private static func collectCandidates(
        in text: String,
        ns: NSString,
        range: NSRange,
        excluded: Set<String>
    ) -> [Candidate] {
        var masked: [NSRange] = []
        var candidates: [Candidate] = []

        for match in googleRegex.matches(in: text, options: [], range: range) {
            masked.append(match.range)
            guard let code = substring(ns, match.range(at: 1)),
                  !shouldReject(code, range: match.range, in: ns, excluded: excluded) else { continue }
            candidates.append(Candidate(code: code, range: match.range))
        }

        for match in separatedRegex.matches(in: text, options: [], range: range) {
            masked.append(match.range)
            guard let left = substring(ns, match.range(at: 1)),
                  let right = substring(ns, match.range(at: 2)),
                  acceptSeparated(left: left, right: right, match: match.range, in: ns) else { continue }
            let code = left + right
            guard !shouldReject(code, range: match.range, in: ns, excluded: excluded) else { continue }
            candidates.append(Candidate(code: code, range: match.range))
        }

        for match in digitRegex.matches(in: text, options: [], range: range) {
            let digitRange = match.range(at: 1)
            guard !masked.contains(where: { contains($0, digitRange) }) else { continue }
            guard let code = substring(ns, digitRange),
                  !shouldReject(code, range: digitRange, in: ns, excluded: excluded) else { continue }
            candidates.append(Candidate(code: code, range: digitRange))
        }

        for match in alnumRegex.matches(in: text, options: [], range: range) {
            let tokenRange = match.range(at: 1)
            guard let code = substring(ns, tokenRange),
                  code.contains(where: \.isNumber),
                  code.contains(where: \.isLetter),
                  !isInsideURLOrEmail(tokenRange, in: ns),
                  !shouldReject(code, range: tokenRange, in: ns, excluded: excluded) else { continue }
            candidates.append(Candidate(code: code, range: tokenRange))
        }
        return candidates
    }

    /// 只接受中间一个空格或横杠的分组。年份，以及前后还连着同种分隔符的长串都排除。
    /// 任一段以 0 开头仍可能是验证码（如 `012 345`）；横杠固话由 `isInsideLandline` 排除。
    private static func acceptSeparated(left: String, right: String, match: NSRange, in text: NSString) -> Bool {
        let total = left.count + right.count
        guard (4...8).contains(total) else { return false }
        if left.count == 4, let year = Int(left), (1900...2099).contains(year) { return false }
        guard left.count <= match.length else { return false }
        let separatorIndex = match.location + (left as NSString).length
        guard let separator = character(at: separatorIndex, in: text) else { return false }
        if continues(match, separator: separator, in: text) { return false }
        return true
    }

    private static func continues(_ range: NSRange, separator: String, in text: NSString) -> Bool {
        if character(after: range, in: text) == separator,
           let next = character(at: range.location + range.length + 1, in: text),
           next.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) {
            return true
        }
        if character(before: range, in: text) == separator,
           let previous = character(at: range.location - 2, in: text),
           previous.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) {
            return true
        }
        return false
    }

    private static func bestCode(among candidates: [Candidate], keywords: [NSRange]) -> String? {
        var best: (code: String, score: Score)?
        for candidate in candidates {
            guard let score = bestScore(for: candidate.range, keywords: keywords),
                  score.gap <= maxKeywordGap else { continue }
            if let current = best {
                if score.isBetter(than: current.score) {
                    best = (candidate.code, score)
                }
            } else {
                best = (candidate.code, score)
            }
        }
        return best?.code
    }

    private static func bestScore(for range: NSRange, keywords: [NSRange]) -> Score? {
        var best: Score?
        for keyword in keywords {
            let score = Score(
                gap: keywordGap(keyword, range),
                afterKeyword: range.location >= keyword.location + keyword.length
            )
            if let current = best {
                if score.isBetter(than: current) {
                    best = score
                }
            } else {
                best = score
            }
        }
        return best
    }

    private static func keywordGap(_ keyword: NSRange, _ candidate: NSRange) -> Int {
        let keywordEnd = keyword.location + keyword.length
        let candidateEnd = candidate.location + candidate.length
        if candidate.location >= keywordEnd {
            return candidate.location - keywordEnd
        }
        if keyword.location >= candidateEnd {
            return keyword.location - candidateEnd
        }
        return 0
    }

    private static func shouldReject(_ code: String, range: NSRange, in text: NSString, excluded: Set<String>) -> Bool {
        if excluded.contains(code) {
            return true
        }
        if isReplyCommand(range, in: text) || hasMarker(tailMarkers, before: range, in: text) || hasMarker(orderMarkers, before: range, in: text) {
            return true
        }
        if isInsideLandline(range, in: text) {
            return true
        }
        let previous = character(before: range, in: text)
        let next = character(after: range, in: text)
        // 千分位逗号后的数字段，以及小数点两侧。句号结尾的 "839201." 仍视为验证码。
        if previous == "." || previous == "," {
            return true
        }
        if next == "." {
            let afterDot = character(at: range.location + range.length + 1, in: text)
            if let afterDot, afterDot.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) {
                return true
            }
        }
        if hasCurrencyPrefix(range, in: text) || hasAmountSuffix(range, in: text) {
            return true
        }
        if looksLikeYear(code, previous: previous, next: next, range: range, in: text) {
            return true
        }
        return false
    }

    private static func isReplyCommand(_ range: NSRange, in text: NSString) -> Bool {
        hasMarker(replyPrefixes, before: range, in: text)
    }

    private static func hasMarker(_ markers: [String], before range: NSRange, in text: NSString) -> Bool {
        let window = trimContextTail(substringBefore(range, length: 24, in: text))
        guard !window.isEmpty else { return false }
        return markers.contains { hasTrailingMarker(window, $0) }
    }

    private static func trimContextTail(_ raw: String) -> String {
        var text = raw
        let separators = CharacterSet(charactersIn: " \t\n\r:：#＃为是")
        while let last = text.unicodeScalars.last, separators.contains(last) {
            text.unicodeScalars.removeLast()
        }
        return text
    }

    private static func hasTrailingMarker(_ window: String, _ marker: String) -> Bool {
        guard !marker.isEmpty,
              let range = window.range(of: marker, options: [.caseInsensitive, .backwards]),
              range.upperBound == window.endIndex else {
            return false
        }
        let markerIsASCII = marker.unicodeScalars.allSatisfy(\.isASCII)
        if markerIsASCII, range.lowerBound > window.startIndex {
            let previous = window[window.index(before: range.lowerBound)]
            if previous.isLetter || previous.isNumber {
                return false
            }
        }
        return true
    }

    /// `010-8888` 这类座机号不拆成验证码。候选若落在以 0 开头、用横杠分段的号码里就排除。
    private static func isInsideLandline(_ range: NSRange, in text: NSString) -> Bool {
        var start = range.location
        var end = range.location + range.length
        while start > 0, isPhonePiece(at: start - 1, in: text) {
            start -= 1
        }
        while end < text.length, isPhonePiece(at: end, in: text) {
            end += 1
        }
        let token = text.substring(with: NSRange(location: start, length: end - start))
        return token.range(of: #"^0\d{2,3}(?:-\d{3,8})+$"#, options: .regularExpression) != nil
    }

    private static func isPhonePiece(at index: Int, in text: NSString) -> Bool {
        guard let ch = character(at: index, in: text) else { return false }
        return ch == "-" || ch.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains)
    }

    private static func hasCurrencyPrefix(_ range: NSRange, in text: NSString) -> Bool {
        let prefix = substringBefore(range, length: 6, in: text)
        if prefix.contains("$") || prefix.contains("¥") || prefix.contains("￥") || prefix.contains("€") {
            return true
        }
        let trimmed = trimContextTail(prefix).uppercased()
        return amountUnits.contains { unit in
            unit.allSatisfy(\.isASCII) && trimmed.hasSuffix(unit)
        }
    }

    private static func hasAmountSuffix(_ range: NSRange, in text: NSString) -> Bool {
        let suffix = substringAfter(range, length: 6, in: text)
        let trimmed = suffix.drop(while: { $0 == " " || $0 == "\t" })
        let upper = String(trimmed).uppercased()
        return amountUnits.contains { upper.hasPrefix($0.uppercased()) }
    }

    private static func looksLikeYear(
        _ code: String,
        previous: String?,
        next: String?,
        range: NSRange,
        in text: NSString
    ) -> Bool {
        guard code.count == 4, let year = Int(code), (1900...2099).contains(year) else {
            return false
        }
        if next == "年" || next == "-" || next == "/" || next == "月" {
            return true
        }
        if previous == "年" || previous == "-" || previous == "/" {
            return true
        }
        let prefix = substringBefore(range, length: 2, in: text)
        if prefix.hasSuffix("年份") || prefix.hasSuffix("年度") {
            return true
        }
        return false
    }

    private static func isInsideURLOrEmail(_ range: NSRange, in text: NSString) -> Bool {
        var start = range.location
        var end = range.location + range.length
        while start > 0, !isTokenBoundary(at: start - 1, in: text) {
            start -= 1
        }
        while end < text.length, !isTokenBoundary(at: end, in: text) {
            end += 1
        }
        let token = text.substring(with: NSRange(location: start, length: end - start)).lowercased()
        return token.contains("://") || token.contains("@") || token.hasPrefix("www.")
    }

    private static func isTokenBoundary(at index: Int, in text: NSString) -> Bool {
        guard let ch = character(at: index, in: text) else { return true }
        return ch == " " || ch == "\n" || ch == "\t" || ch == "\r"
            || ch == "，" || ch == "。" || ch == "、" || ch == "；"
            || ch == "(" || ch == ")" || ch == "（" || ch == "）"
    }

    private static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        inner.location >= outer.location && inner.location + inner.length <= outer.location + outer.length
    }

    private static func substring(_ text: NSString, _ range: NSRange) -> String? {
        guard range.location != NSNotFound, range.length > 0, range.location + range.length <= text.length else {
            return nil
        }
        return text.substring(with: range)
    }

    private static func character(before range: NSRange, in text: NSString) -> String? {
        character(at: range.location - 1, in: text)
    }

    private static func character(after range: NSRange, in text: NSString) -> String? {
        character(at: range.location + range.length, in: text)
    }

    private static func character(at index: Int, in text: NSString) -> String? {
        guard index >= 0, index < text.length else { return nil }
        return text.substring(with: NSRange(location: index, length: 1))
    }

    private static func substringBefore(_ range: NSRange, length: Int, in text: NSString) -> String {
        let start = max(0, range.location - length)
        let count = range.location - start
        guard count > 0 else { return "" }
        return text.substring(with: NSRange(location: start, length: count))
    }

    private static func substringAfter(_ range: NSRange, length: Int, in text: NSString) -> String {
        let start = range.location + range.length
        guard start < text.length else { return "" }
        let count = min(length, text.length - start)
        guard count > 0 else { return "" }
        return text.substring(with: NSRange(location: start, length: count))
    }
}
