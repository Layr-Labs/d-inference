import Foundation

/// Reads the Secure Boot value `system_profiler -json SPiBridgeDataType` prints,
/// in any language it prints it in. SPiBridgeReporter localizes
/// `ibridge_secure_boot` into the Mac's primary language (Apple's table:
/// `appleTablePath`), so a Mac set to Traditional Chinese reports Full Security
/// as "完整安全性". A value names a policy only when it EXACTLY equals (around
/// whitespace) Apple's English label or one of its translations, in the Mac's
/// own table or the copy below, and every match in both names the SAME policy. Anything
/// else, including a value two policies share, names none: the reading stays
/// unknown, and a release build keeps serving off (`SecureBootPolicy.classify`).
/// No substring or fuzzy match, and no locale is ever written.
enum SecureBootLabels {
    /// Apple's English labels (the table's keys) and the policy each names.
    static let english: [String: SecureBootPolicy] = [
        "Full Security": .full,
        "Reduced Security": .reduced,
        "Medium Security": .reduced,
        "Permissive Security": .permissive,
        "No Security": .permissive,
    ]

    /// SPiBridgeReporter's strings on this Mac (the sealed system volume).
    static let appleTablePath =
        "/System/Library/SystemProfiler/SPiBridgeReporter.spreporter/Contents/Resources/Localizable.loctable"

    /// The policy `label` names, or nil.
    static func policy(forLabel label: String) -> SecureBootPolicy? {
        policy(forLabel: label, tables: [appleTables, embedded])
    }

    static func policy(forLabel label: String, tables: [[String: [String: String]]]) -> SecureBootPolicy? {
        let value = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        var named = Set<SecureBootPolicy>()
        if let policy = english[value] { named.insert(policy) }
        for languages in tables {
            for translations in languages.values {
                for (key, policy) in english
                where translations[key]?.trimmingCharacters(in: .whitespacesAndNewlines) == value {
                    named.insert(policy)
                }
            }
        }
        return named.count == 1 ? named.first : nil
    }

    /// The Mac's own table, read once from the fixed path; empty when it can't
    /// be read, and then only the copy below is used.
    static let appleTables: [String: [String: String]] = loadTables(atPath: appleTablePath)

    /// The most of a table file read; Apple's is about 30 KB.
    static let maxTableBytes = 1 << 20

    /// A `.loctable` property list (language -> key -> string), kept to the
    /// five labels: a regular file opened without following a symbolic link,
    /// at most `maxTableBytes`. Anything else is an empty table.
    static func loadTables(atPath path: String) -> [String: [String: String]] {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return [:] }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxTableBytes,
              let data = try? file.read(upToCount: maxTableBytes + 1), data.count <= maxTableBytes,
              let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return [:] }
        var tables: [String: [String: String]] = [:]
        for (language, value) in root {
            guard let entries = value as? [String: Any] else { continue }
            var table: [String: String] = [:]
            for key in english.keys {
                if let text = entries[key] as? String { table[key] = text }
            }
            if !table.isEmpty { tables[language] = table }
        }
        return tables
    }

    /// The five labels of Apple's table on macOS 27.2.1 (26B131), all 41
    /// languages, for a Mac whose own table can't be read. Norwegian prints
    /// "Middels sikkerhet" for both Medium and Permissive Security, so that value
    /// names no policy.
    static let embedded: [String: [String: String]] = [
        "ar": ["Full Security": "تأمين كامل", "Reduced Security": "تأمين مخفَّض", "Medium Security": "تأمين متوسط", "Permissive Security": "تأمين متساهل", "No Security": "بلا تأمين"],
        "ca": ["Full Security": "Seguretat màxima", "Reduced Security": "Seguretat reduïda", "Medium Security": "Seguretat mitjana", "Permissive Security": "Seguretat permissiva", "No Security": "Sense seguretat"],
        "cs": ["Full Security": "Úplné zabezpečení", "Reduced Security": "Snížené zabezpečení", "Medium Security": "Střední zabezpečení", "Permissive Security": "Propustné zabezpečení", "No Security": "Žádné zabezpečení"],
        "da": ["Full Security": "Fuld sikkerhed", "Reduced Security": "Reduceret sikkerhed", "Medium Security": "Medium sikkerhed", "Permissive Security": "Tolerant sikkerhed", "No Security": "Ingen sikkerhed"],
        "de": ["Full Security": "Volle Sicherheit", "Reduced Security": "Reduzierte Sicherheit", "Medium Security": "Mittlere Sicherheit", "Permissive Security": "Permissive Sicherheit", "No Security": "Ohne Sicherheit"],
        "el": ["Full Security": "Πλήρης ασφάλεια", "Reduced Security": "Μειωμένη ασφάλεια", "Medium Security": "Μέτρια ασφάλεια", "Permissive Security": "Επιτρεπτική ασφάλεια", "No Security": "Καμία ασφάλεια"],
        "en": ["Full Security": "Full Security", "Reduced Security": "Reduced Security", "Medium Security": "Medium Security", "Permissive Security": "Permissive Security", "No Security": "No Security"],
        "en_AU": ["Full Security": "Full Security", "Reduced Security": "Reduced Security", "Medium Security": "Medium Security", "Permissive Security": "Permissive Security", "No Security": "No Security"],
        "en_GB": ["Full Security": "Full Security", "Reduced Security": "Reduced Security", "Medium Security": "Medium Security", "Permissive Security": "Permissive Security", "No Security": "No Security"],
        "es": ["Full Security": "Seguridad máxima", "Reduced Security": "Seguridad reducida", "Medium Security": "Seguridad media", "Permissive Security": "Seguridad permisiva", "No Security": "Sin seguridad"],
        "es_419": ["Full Security": "Máxima seguridad", "Reduced Security": "Seguridad reducida", "Medium Security": "Seguridad media", "Permissive Security": "Seguridad permisiva", "No Security": "Sin seguridad"],
        "es_US": ["Full Security": "Máxima seguridad", "Reduced Security": "Seguridad reducida", "Medium Security": "Seguridad media", "Permissive Security": "Seguridad permisiva", "No Security": "Sin seguridad"],
        "fi": ["Full Security": "Täysi suojaus", "Reduced Security": "Alennettu suojaus", "Medium Security": "Keskitason suojaus", "Permissive Security": "Salliva suojaus", "No Security": "Ei suojausta"],
        "fr": ["Full Security": "Sécurité maximale", "Reduced Security": "Sécurité réduite", "Medium Security": "Sécurité normale", "Permissive Security": "Sécurité moyenne", "No Security": "Aucune sécurité"],
        "fr_CA": ["Full Security": "Sécurité maximale", "Reduced Security": "Sécurité réduite", "Medium Security": "Sécurité normale", "Permissive Security": "Sécurité permissive", "No Security": "Aucune sécurité"],
        "he": ["Full Security": "אבטחה מלאה", "Reduced Security": "אבטחה מופחתת", "Medium Security": "אבטחה בינונית", "Permissive Security": "אבטחה מתירנית", "No Security": "ללא אבטחה"],
        "hi": ["Full Security": "पूर्ण सुरक्षा", "Reduced Security": "कम की गई सुरक्षा", "Medium Security": "मध्यम सुरक्षा", "Permissive Security": "परमिसिव सुरक्षा", "No Security": "कोई सुरक्षा नहीं"],
        "hr": ["Full Security": "Potpuna zaštita", "Reduced Security": "Smanjena sigurnost", "Medium Security": "Srednja zaštita", "Permissive Security": "Popustljiva sigurnost", "No Security": "Bez zaštite"],
        "hu": ["Full Security": "Teljes biztonság", "Reduced Security": "Csökkentett biztonság", "Medium Security": "Közepes biztonság", "Permissive Security": "Megengedő biztonság", "No Security": "Nincs biztonság"],
        "id": ["Full Security": "Keamanan Penuh", "Reduced Security": "Keamanan yang Dikurangi", "Medium Security": "Keamanan Sedang", "Permissive Security": "Keamanan Permisif", "No Security": "Tidak Ada Keamanan"],
        "it": ["Full Security": "Sicurezza totale", "Reduced Security": "Sicurezza ridotta", "Medium Security": "Sicurezza media", "Permissive Security": "Sicurezza assente", "No Security": "Nessuna sicurezza"],
        "ja": ["Full Security": "完全なセキュリティ", "Reduced Security": "低セキュリティ", "Medium Security": "中程度のセキュリティ", "Permissive Security": "セキュリティ制限なし", "No Security": "セキュリティなし"],
        "ko": ["Full Security": "완전 보안", "Reduced Security": "부분 보안", "Medium Security": "중간 보안", "Permissive Security": "최소 보안", "No Security": "보안 없음"],
        "ms": ["Full Security": "Keselamatan Penuh", "Reduced Security": "Keselamatan Dikurangkan", "Medium Security": "Keselamatan Sederhana", "Permissive Security": "Keselamatan Permisif", "No Security": "Tiada Keselamatan"],
        "nl": ["Full Security": "Volledige beveiliging", "Reduced Security": "Verminderde beveiliging", "Medium Security": "Gemiddelde beveiliging", "Permissive Security": "Lichte beveiliging", "No Security": "Geen beveiliging"],
        "no": ["Full Security": "Full sikkerhet", "Reduced Security": "Redusert sikkerhet", "Medium Security": "Middels sikkerhet", "Permissive Security": "Middels sikkerhet", "No Security": "Ingen sikkerhet"],
        "pl": ["Full Security": "Pełna ochrona", "Reduced Security": "Obniżony poziom zabezpieczeń", "Medium Security": "Średnia ochrona", "Permissive Security": "Luźne zabezpieczenia", "No Security": "Bez ochrony"],
        "pt_BR": ["Full Security": "Segurança Total", "Reduced Security": "Segurança Reduzida", "Medium Security": "Segurança Média", "Permissive Security": "Segurança Permissiva", "No Security": "Sem Segurança"],
        "pt_PT": ["Full Security": "Segurança total", "Reduced Security": "Segurança reduzida", "Medium Security": "Segurança média", "Permissive Security": "Segurança permissiva", "No Security": "Sem segurança"],
        "ro": ["Full Security": "Securitate completă", "Reduced Security": "Securitate redusă", "Medium Security": "Securitate medie", "Permissive Security": "Securitate permisivă", "No Security": "Fără securitate"],
        "ru": ["Full Security": "Высший уровень безопасности", "Reduced Security": "Сниженный уровень безопасности", "Medium Security": "Средний уровень безопасности", "Permissive Security": "Низкий уровень безопасности", "No Security": "Функции безопасности выключены"],
        "sk": ["Full Security": "Plné zabezpečenie", "Reduced Security": "Znížené zabezpečenie", "Medium Security": "Stredné zabezpečenie", "Permissive Security": "Priepustné zabezpečenie", "No Security": "Bez zabezpečenia"],
        "sl": ["Full Security": "Polna varnost", "Reduced Security": "Zmanjšana varnost", "Medium Security": "Srednja varnost", "Permissive Security": "Dopustna varnost", "No Security": "Ni varnosti"],
        "sv": ["Full Security": "Full säkerhet", "Reduced Security": "Minskad säkerhet", "Medium Security": "Medelsäkerhet", "Permissive Security": "Tillåtande säkerhet", "No Security": "Ingen säkerhet"],
        "th": ["Full Security": "ความปลอดภัยแบบเต็ม", "Reduced Security": "ความปลอดภัยแบบลดลง", "Medium Security": "ความปลอดภัยปานกลาง", "Permissive Security": "ความปลอดภัยที่อนุญาต", "No Security": "ไม่มีความปลอดภัย"],
        "tr": ["Full Security": "Tam Güvenlik", "Reduced Security": "Azaltılmış Güvenlik", "Medium Security": "Orta Düzey Güvenlik", "Permissive Security": "Sıkı Olmayan Güvenlik", "No Security": "Güvenlik Yok"],
        "uk": ["Full Security": "Повна безпека", "Reduced Security": "Послаблена безпека", "Medium Security": "Середня безпека", "Permissive Security": "Дозвільна безпека", "No Security": "Без захисту"],
        "vi": ["Full Security": "Bảo mật đầy đủ", "Reduced Security": "Bảo mật hạ cấp", "Medium Security": "Bảo mật trung bình", "Permissive Security": "Bảo mật tùy chọn", "No Security": "Không bảo mật"],
        "zh_CN": ["Full Security": "完整安全性", "Reduced Security": "降低安全性", "Medium Security": "中等安全性", "Permissive Security": "宽松安全性", "No Security": "无安全性"],
        "zh_HK": ["Full Security": "完整保安", "Reduced Security": "較低保安", "Medium Security": "中等保安", "Permissive Security": "寬鬆保安", "No Security": "無保安"],
        "zh_TW": ["Full Security": "完整安全性", "Reduced Security": "較低安全性", "Medium Security": "中等安全性", "Permissive Security": "寬鬆安全性", "No Security": "無安全性"],
    ]
}
