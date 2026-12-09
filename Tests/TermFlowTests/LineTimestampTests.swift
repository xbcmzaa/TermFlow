import Foundation
import Testing
@testable import TermFlow

@Suite("终端行时间戳")
struct LineTimestampTests {

    @Test("每个逻辑行只加一次时间戳")
    func stampsEachLineOnce() {
        let decorator = LineTimestampDecorator()
        let output = decorator.decorate(Array("hello\nworld\n".utf8))
        let text = String(decoding: output, as: UTF8.self)

        let matches = text.matches(of: /\[\d{2}:\d{2}:\d{2}\]/)
        #expect(matches.count == 2)
        #expect(text.contains("hello"))
        #expect(text.contains("world"))
    }

    @Test("不破坏 ANSI 控制序列")
    func doesNotSplitAnsiSequences() {
        let decorator = LineTimestampDecorator()
        let output = decorator.decorate(Array("\u{1B}[31mERROR\u{1B}[0m\n".utf8))
        let text = String(decoding: output, as: UTF8.self)

        #expect(text.contains("\u{1B}[31mERROR\u{1B}[0m"))
        #expect(text.hasPrefix("\u{1B}[2m["))
    }

    @Test("回车重绘不重复打时间戳")
    func skipsCarriageReturnRedraw() {
        let decorator = LineTimestampDecorator()
        let output = decorator.decorate(Array("50%\r100%\n".utf8))
        let text = String(decoding: output, as: UTF8.self)

        #expect(text.matches(of: /\[\d{2}:\d{2}:\d{2}\]/).count == 1)
    }

    @Test("关闭后从下一次换行恢复")
    func resetWaitsForNextLine() {
        let decorator = LineTimestampDecorator()
        decorator.reset()
        let first = String(decoding: decorator.decorate(Array("mid-line".utf8)), as: UTF8.self)
        #expect(first == "mid-line")

        let second = String(decoding: decorator.decorate(Array("\nnext\n".utf8)), as: UTF8.self)
        #expect(second.matches(of: /\[\d{2}:\d{2}:\d{2}\]/).count == 1)
    }
}
