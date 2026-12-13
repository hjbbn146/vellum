//
//  Lang.swift
//  SigCheck
//
//  1.3：跟随系统语言。
//  只做中英两种：系统语言是 zh 系列 → 中文；其它一律英文。
//  Swift 里大量字符串是拼接出来的（Text 的 LocalizedStringKey 接不住），
//  所以这里给了一个显式的 t(zh, en)，需要翻译的地方直接调用。
//

import Foundation

enum Lang {
    /// 系统首选语言是否中文（zh-Hans / zh-Hant / zh-HK 都算）。
    static var isChinese: Bool {
        let code = Locale.preferredLanguages.first ?? "en"
        return code.lowercased().hasPrefix("zh")
    }

    /// 中英二选一。
    static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    /// 报告里给机器看的字段名：英文模式也保留原样，方便搜索。
    static func field(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}
