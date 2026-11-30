import Foundation

/// `i18n.getMessage` as in Chrome for the messages WebKit gets wrong: a
/// substitution written right after another character (`"v$version$"`,
/// `"v$1"`) loses everything before it, itself included (Tampermonkey's
/// dashboard showed its message's name, "v0version0", for its version).
///
/// Only those messages are rebuilt, from the extension's own
/// `messages.json`; WebKit answers all the others. In pages, the files are
/// read when first needed; a service worker can't read a file at once, so
/// Ombre's copy carries the messages concerned (`ExtensionComplementPackage`).
enum ExtensionMessagesFix {
    /// The locales Chrome knows (`_locales/<code>`): the only folders it reads.
    static let chromeLocales = [
        "am", "ar", "bg", "bn", "ca", "cs", "da", "de", "el", "en", "en_AU", "en_GB", "en_US", "es", "es_419",
        "et", "fa", "fi", "fil", "fr", "gu", "he", "hi", "hr", "hu", "id", "it", "ja", "kn", "ko", "lt", "lv",
        "ml", "mr", "ms", "nb", "nl", "pl", "pt_BR", "pt_PT", "ro", "ru", "sk", "sl", "sr", "sv", "sw", "ta",
        "te", "th", "tr", "uk", "vi", "zh_CN", "zh_TW"
    ]

    /// A message WebKit gets wrong: a substitution right after a character.
    static let affectedPattern = #"[^\s]\$(?:[1-9]|[A-Za-z0-9_@]+\$)"# // not shown

    /// The messages WebKit gets wrong in any locale, by locale then
    /// lowercased name, with each locale's own (to know which one answers),
    /// as a JavaScript literal (`null` when none): `file` reads the package.
    static func workerTable(file: (String) -> Data?) -> String {
        guard let pattern = try? NSRegularExpression(pattern: affectedPattern) else { return "null" }
        var all: [String: [String: [String: Any]]] = [:]
        var names = Set<String>()
        for locale in chromeLocales {
            guard let data = file("_locales/\(locale)/messages.json"),
                  let messages = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            var entries: [String: [String: Any]] = [:]
            for (name, value) in messages {
                guard let entry = value as? [String: Any], let message = entry["message"] as? String else { continue }
                var kept: [String: Any] = ["message": message]
                if let placeholders = entry["placeholders"] as? [String: Any] { kept["placeholders"] = placeholders }
                entries[name.lowercased()] = kept
                if pattern.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) != nil {
                    names.insert(name.lowercased())
                }
            }
            all[locale] = entries
        }
        let table = all.compactMapValues { entries -> [String: [String: Any]]? in
            let kept = entries.filter { names.contains($0.key) }
            return kept.isEmpty ? nil : kept
        }
        guard !table.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: table, options: [.sortedKeys]),
              let literal = String(data: data, encoding: .utf8)
        else { return "null" }
        return literal
    }

    /// The complement's part: `table` is the worker's (`workerTable`), or
    /// `null` in a page, which reads the files itself.
    static func part(table: String) -> String {
        #"""
            (() => {
            const fixedTable = \#(table);
            const affected = /\#(affectedPattern)/;
            const cache = {};
            // A locale's messages, by lowercased name (Chrome's names
            // ignore case); null when it has none.
            const messages = locale => {
                if (locale in cache) return cache[locale];
                let found = null;
                if (fixedTable) {
                    found = fixedTable[locale] || null;
                } else if (!isWorker && typeof XMLHttpRequest === "function") {
                    try {
                        const request = new XMLHttpRequest();
                        request.open("GET", root.runtime.getURL("_locales/" + locale + "/messages.json"), false);
                        request.send(null);
                        if (request.status === 200 || request.status === 0 && request.responseText) {
                            const parsed = JSON.parse(request.responseText);
                            found = {};
                            for (const name of Object.keys(parsed || {})) found[name.toLowerCase()] = parsed[name];
                        }
                    } catch (e) {}
                }
                return cache[locale] = found;
            };
            // Chrome's text: placeholders, then $1…$9, then $$.
            const build = (entry, substitutions) => {
                const values = substitutions === undefined || substitutions === null ? []
                    : (Array.isArray(substitutions) ? substitutions : [substitutions]).map(value => String(value));
                const placeholders = {};
                for (const [name, value] of Object.entries(entry.placeholders || {})) {
                    const content = value && value.content !== undefined ? value.content : "";
                    placeholders[name.toLowerCase()] = String(content);
                }
                return String(entry.message)
                    .replace(/\$([A-Za-z0-9_@]+)\$/g, (whole, name) =>
                        name.toLowerCase() in placeholders ? placeholders[name.toLowerCase()] : whole)
                    .replace(/\$(\$|[1-9])/g, (whole, which) =>
                        which === "$" ? "$" : String(values[Number(which) - 1] ?? ""));
            };
            for (const namespace of new Set([globalThis.browser, globalThis.chrome])) {
                const i18n = namespace && namespace.i18n;
                if (!i18n || typeof i18n.getMessage !== "function" || i18n.getMessage.__ombreFixed) continue;
                const native = i18n.getMessage;
                let order = null;
                const fixed = function (name, substitutions) {
                    const answer = native.apply(i18n, arguments);
                    if (typeof name !== "string" || name.startsWith("@@")) return answer;
                    if (!order) {
                        const ui = String(native.call(i18n, "@@ui_locale") || "").replace(/-/g, "_");
                        order = [ui, ui.split("_")[0], String(manifest.default_locale || "")]
                            .filter((locale, index, all) => locale && all.indexOf(locale) === index);
                    }
                    const key = name.toLowerCase();
                    for (const locale of order) {
                        const table = messages(locale);
                        const entry = table && table[key];
                        if (!entry || typeof entry.message !== "string") continue;
                        return affected.test(entry.message) ? build(entry, substitutions) : answer;
                    }
                    return answer;
                };
                try { Object.defineProperty(fixed, "__ombreFixed", { value: true }); } catch (e) {}
                try { Object.defineProperty(i18n, "getMessage", { value: fixed, writable: true, configurable: true }); }
                catch (e) { try { i18n.getMessage = fixed; } catch (e2) {} }
            }
            })();

        """#
    }
}
