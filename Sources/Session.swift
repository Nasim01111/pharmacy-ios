import Foundation
import SwiftUI
import Security

struct SavedServer: Codable, Identifiable, Equatable {
    var base: String
    var token: String
    var name: String

    var id: String { base }
}

/// حالة الاتصال بالكمبيوتر: العنوان + كود الدخول + بيانات السيرفر (اسم الصيدلية، الوحدات، النسخة).
final class Session: ObservableObject {

    static let defaultUnits = ["Box", "Tablet", "Capsule", "Drop", "Cream", "Syrup", "Spray", "Strip",
                               "Bottle", "Tube", "Sachet", "Piece", "Ampoule", "Vial", "Pack"]

    private static let savedKey = "pharmacy_saved_servers"

    @Published private(set) var api: ApiClient?
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var pharmacy = ""
    @Published private(set) var serverVersion = ""
    @Published private(set) var units: [String] = Session.defaultUnits
    @Published private(set) var saved: [SavedServer] = []
    @Published private(set) var lastAddress = ""
    @Published private(set) var lastCode = ""
    @Published var error: String?

    // MARK: - الجهاز (سيرفر 1.1.29+)
    /// الصلاحيات اللي السيرفر قال عليها. السجل متاح دايمًا.
    @Published private(set) var allow = DeviceAllow()
    @Published private(set) var deviceKey = ""

    enum ConnectError: Equatable {
        case none
        case network      // الكمبيوتر مردش
        case auth         // الكمبيوتر رد والكود مرفوض
        case other
    }

    @Published private(set) var errorKind: ConnectError = .none

    init() {
        load()
    }

    // MARK: - التخزين

    /// الكود بيتحفظ في الـKeychain مش في UserDefaults. لو الـKeychain مش متاح
    /// (سيمولاتور قديم مثلًا) بنرجع لـUserDefaults عشان الاتصال مايتعطّلش.
    private func load() {
        if let data = Keychain.load(account: "servers"),
           let list = try? JSONDecoder().decode([SavedServer].self, from: data) {
            saved = list
        } else if let data = UserDefaults.standard.data(forKey: Session.savedKey),
                  let list = try? JSONDecoder().decode([SavedServer].self, from: data) {
            // ترقية: بننقلها للـKeychain ونمسحها من UserDefaults
            saved = list
            Keychain.save(data, account: "servers")
            UserDefaults.standard.removeObject(forKey: Session.savedKey)
        }
        if let first = saved.first {
            lastAddress = first.base
            lastCode = first.token
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        Keychain.save(data, account: "servers")
        if Keychain.load(account: "servers") == nil {
            // الـKeychain رفض: بنحفظها في UserDefaults بدل ما نضيّع الكمبيوتر المحفوظ
            UserDefaults.standard.set(data, forKey: Session.savedKey)
        }
    }

    private func remember(_ entry: SavedServer) {
        saved.removeAll { $0.base == entry.base }
        saved.insert(entry, at: 0)
        if saved.count > 6 { saved = Array(saved.prefix(6)) }
        persist()
    }

    func forget(_ entry: SavedServer) {
        saved.removeAll { $0.base == entry.base }
        persist()
    }

    // MARK: - الجهاز

    private static let deviceKeysKey = "pharmacy_device_keys"

    private func deviceKeyMap() -> [String: String] {
        if let data = Keychain.load(account: "devicekeys"),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            return map
        }
        return (UserDefaults.standard.dictionary(forKey: Session.deviceKeysKey) as? [String: String]) ?? [:]
    }

    private func saveDeviceKeyMap(_ map: [String: String]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        Keychain.save(data, account: "devicekeys")
        if Keychain.load(account: "devicekeys") != nil {
            UserDefaults.standard.removeObject(forKey: Session.deviceKeysKey)
        } else {
            // الـKeychain رفض: بنسيبها في UserDefaults بدل ما نضيّع مفاتيح الأجهزة
            UserDefaults.standard.set(map, forKey: Session.deviceKeysKey)
        }
    }

    private func savedDeviceKey(_ base: String) -> String {
        deviceKeyMap()[base] ?? ""
    }

    private func rememberDeviceKey(_ key: String, base: String) {
        var map = deviceKeyMap()
        map[base] = key
        saveDeviceKeyMap(map)
    }

    private func forgetDeviceKey(_ base: String) {
        var map = deviceKeyMap()
        map.removeValue(forKey: base)
        saveDeviceKeyMap(map)
        deviceKey = ""
    }

    /// تسجيل الجهاز: بيبعت المفتاح المحفوظ، وأول مرة أو لو المفتاح اتشال بيسجّل واحد جديد
    @discardableResult
    func registerDevice(_ client: ApiClient, base: String, fresh: Bool = false) async -> Bool {
        let stored = fresh ? "" : savedDeviceKey(base)
        do {
            let reply = try await client.deviceHello(key: stored)
            if !reply.key.isEmpty {
                client.deviceKey = reply.key
                deviceKey = reply.key
                rememberDeviceKey(reply.key, base: base)
            }
            allow = reply.allow
            return true
        } catch let err as ApiError where err.code == "device_revoked" && !stored.isEmpty {
            forgetDeviceKey(base)
            return await registerDevice(client, base: base, fresh: true)
        } catch {
            return false
        }
    }

    /// تحديث الصلاحيات من رد 403 اللي جواه allow
    func applyAllow(_ value: DeviceAllow) {
        allow = value
    }

    /// الصلاحيات الحالية من /api/device/me
    func refreshAllow() async {
        guard let api = api else { return }
        if let fresh = try? await api.deviceMe() { allow = fresh }
    }

    // MARK: - الاتصال

    /// على أول فتح: بيجرّب آخر كمبيوتر اتحفظ من غير ما يسأل
    func bootstrap() async {
        guard !connected, let first = saved.first else { return }
        _ = await connect(address: first.base, code: first.token, silent: true)
    }

    /// أصناف الكمبيوتر للاقتراحات. بتتقرا مرة بعد الاتصال، ولما نرجع للتطبيق، وبعد الدفعات.
    /// لو القراية فشلت، النسخة القديمة بتفضل زي ما هي ومفيش حاجة بتتعلّق.
    @Published private(set) var items: [ItemSuggestion] = []
    private var itemsLoadedAt: Date?

    func loadItems(force: Bool = false) async {
        guard let api = api else { return }
        if !force, let stamp = itemsLoadedAt, Date().timeIntervalSince(stamp) < 60 { return }
        guard let fresh = try? await api.items() else { return }
        items = fresh
        itemsLoadedAt = Date()
    }

    /// نبضة قصيرة للكمبيوتر: بتخلي الجهاز يبان متصل في نافذة الأجهزة
    func beat() async {
        guard let api = api else { return }
        await api.beat()
    }

    /// نقطة الاتصال اللي فوق في شاشة اليوم: نعم لو الكمبيوتر رد
    @Published var online: Bool?

    func checkOnline() async {
        guard let api = api else {
            online = false
            return
        }
        let ok = await api.quickPing()
        if Task.isCancelled { return }
        online = ok
    }

    /// 401 في أي طلب: الكود بقى مش مقبول، نرجّعه لشاشة الاتصال
    func handleUnauthorized() {
        connected = false
        api = nil
        online = false
        errorKind = .auth
        error = "كود الدخول مش مقبول. اتصل تاني."
    }

    @discardableResult
    func connect(address: String, code: String, silent: Bool = false) async -> Bool {
        let base = Format.normalizeBase(address)
        let token = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else {
            if !silent { error = "اكتب عنوان الكمبيوتر زي 192.168.1.5:38770" }
            return false
        }
        guard !token.isEmpty else {
            if !silent { error = "اكتب كود الدخول اللي في نافذة «الموبايل» جوه البرنامج" }
            return false
        }
        connecting = true
        if !silent {
            error = nil
            errorKind = .none
        }
        let probe = ApiClient(base: base, token: token, requestTimeout: 12, resourceTimeout: 25)

        // 1) الكمبيوتر بيرد؟ (/api/ping من غير كود)
        let info: ServerInfo
        do {
            info = try await probe.ping()
        } catch {
            let apiText = (error as? ApiError)?.message ?? ""
            let text = apiText.isEmpty ? "مفيش رد من الكمبيوتر." : apiText
            connecting = false
            if !silent {
                self.error = text
                self.errorKind = .network
            }
            if silent {
                self.lastAddress = base
                self.lastCode = token
            }
            return false
        }

        // 2) الكود مقبول؟ (السجل مش محتاج Fly، فبيشتغل على كمبيوتر مفيهوش قاعدة بيانات)
        do {
            _ = try await probe.history(limit: 1)
        } catch let apiError as ApiError where apiError.isUnauthorized || apiError.isThrottled {
            connecting = false
            let text = apiError.message.isEmpty ? "كود الدخول غلط أو ناقص" : apiError.message
            if !silent {
                self.error = text
                self.errorKind = .auth
            }
            return false
        } catch {
            // السيرفر رد بس الطلب ده فشل: مش مشكلة كود دخول، نكمّل عادي
        }

        // 3) تمام: متصل
        let client = ApiClient(base: base, token: token)
        api = client
        connected = true
        online = true
        // صلاحيات الكمبيوتر الجديد: بنرجّعها للافتراضي قبل التسجيل عشان ما نورثش
        // صلاحيات كمبيوتر قديم لو التسجيل فشل
        allow = DeviceAllow()
        deviceKey = ""
        // 4) تسجيل الجهاز وصلاحياته
        await registerDevice(client, base: base)
        Task { @MainActor in await self.loadItems(force: true) }
        error = nil
        errorKind = .none
        lastAddress = base
        lastCode = token
        apply(info)
        remember(SavedServer(base: base, token: token, name: info.pharmacy))
        connecting = false
        return true
    }

    func disconnect() {
        api = nil
        connected = false
        online = nil
        error = nil
    }

    func refreshInfo() async {
        guard let api = api else { return }
        if let info = try? await api.ping() {
            apply(info)
        }
    }

    private func apply(_ info: ServerInfo) {
        pharmacy = info.pharmacy
        serverVersion = info.version
        if !info.units.isEmpty { units = info.units }
    }

    // MARK: - الأخطاء

    /// بيحوّل الخطأ لنص عربي، ولو الكود بقى غلط بيرجّع المستخدم لشاشة الاتصال
    func message(for error: Error) -> String {
        guard let apiError = error as? ApiError else { return "حصل خطأ. جرّب تاني." }
        // مفتاح الجهاز اتشال من الكمبيوتر: بنسجّل من جديد بدل ما نوقّف الشغل
        if apiError.code == "device_revoked" {
            if let api = api {
                let base = api.base
                Task { await self.registerDevice(api, base: base, fresh: true) }
            }
            return "الجهاز اتسجل من جديد على الكمبيوتر. جرّب تاني."
        }
        // قسم مش مسموح للجهاز ده
        if apiError.code == "not_allowed" {
            let box = jObj(apiError.payload["allow"])
            if !box.isEmpty { allow = DeviceAllow(json: box) }
            return apiError.message.isEmpty ? "القسم ده مش مسموح للجهاز ده." : apiError.message
        }
        if apiError.isUnauthorized {
            connected = false
            self.api = nil
            errorKind = .auth
            self.error = apiError.message.isEmpty ? "كود الدخول غلط أو ناقص" : apiError.message
        }
        return apiError.message.isEmpty ? "حصل خطأ. جرّب تاني." : apiError.message
    }
}

// MARK: - خزنة المفاتيح

/// كود الدخول ومفاتيح الأجهزة بيتحفظوا في Keychain النظام، مش في UserDefaults
enum Keychain {
    private static let service = "eg.pharmacy.mobile.secrets"

    static func save(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
