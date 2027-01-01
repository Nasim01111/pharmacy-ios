import Foundation
import SwiftUI

/// بيانات القوايم: فواتير Fly اللي عليها ملاحظات، الحسابات، السجل، والفاتورة المفتوحة.
final class InvoicesStore: ObservableObject {

    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    @Published var memos: [Memo] = []
    @Published var accounts: [AccountFilter] = []
    @Published var listState: LoadState = .idle
    @Published var query = ""
    @Published var company = ""
    /// «كل البيعات»: مفعّل = كل البيعات، مقفول = بس اللي فيها ملاحظات (الافتراضي)
    @Published var allSales = false

    @Published var history: [HistoryItem] = []
    @Published var historyState: LoadState = .idle

    /// صفحة فواتير Fly: اليوم المختار (فاضي = النهاردة)، وتاريخ السيرفر، وقايمة الأيام
    @Published var flyDay = ""
    @Published var flyToday = ""
    @Published var flyDays: [DaySummary] = []

    /// اليوم اللي بنقراه: اللي اختاره، وإلا النهاردة عند السيرفر، وإلا النهاردة عند الموبايل
    var flySelectedDate: String {
        if !flyDay.isEmpty { return flyDay }
        return flyToday.isEmpty ? Format.todayKey() : flyToday
    }

    /// كاش قصير للقوايم اللي بتتغيّر ببطء: العملاء والأيام.
    /// الرجوع للتاب في خلال دقيقتين مابيبعتش طلب ليهم تاني.
    private static let listCacheWindow: TimeInterval = 120
    private var daysLoadedAt: Date?
    private var accountsLoadedAt: Date?

    private func fresh(_ stamp: Date?) -> Bool {
        guard let stamp = stamp else { return false }
        return Date().timeIntervalSince(stamp) < InvoicesStore.listCacheWindow
    }

    /// قايمة الأيام من السيرفر. لو النسخة على الكمبيوتر قديمة، بنسيبها فاضية
    /// والشاشة بتبنيها من المذكرات اللي معاها.
    func loadFlyDays(api: ApiClient, force: Bool = false) async {
        if !force, !flyDays.isEmpty, fresh(daysLoadedAt) { return }
        // فشل الشبكة مش سبب نمسح القايمة: القديمة أفضل من قايمة فاضية
        guard let result = try? await api.flyDays() else { return }
        if !result.today.isEmpty { flyToday = result.today }
        flyDays = result.days.filter { !$0.date.isEmpty }
        daysLoadedAt = Date()
    }

    @Published private(set) var details: [Int: TicketDetail] = [:]
    @Published private(set) var created: [Int: CreatedInvoice] = [:]

    // MARK: - القايمة

    /// رقم كل طلب: لو طلب أحدث بدأ، رد الطلب القديم بيتشال ومابيكتبش فوقه
    private var memosGeneration = 0
    private var historyGeneration = 0

    func loadMemos(api: ApiClient, quiet: Bool = false) async {
        memosGeneration += 1
        let generation = memosGeneration
        if !quiet { listState = .loading }
        do {
            let items = try await api.memos(query: query, company: company, date: flySelectedDate,
                                            allSales: allSales)
            guard generation == memosGeneration else { return }
            memos = items
            listState = .loaded
        } catch {
            if Task.isCancelled { return }
            guard generation == memosGeneration else { return }
            let text = (error as? ApiError)?.message ?? "مش قادر أجيب الفواتير"
            listState = .failed(text)
        }
    }

    func loadAccounts(api: ApiClient, force: Bool = false) async {
        if !force, !accounts.isEmpty, fresh(accountsLoadedAt) { return }
        guard let items = try? await api.accounts() else { return }
        accounts = items
        accountsLoadedAt = Date()
        if !company.isEmpty && !items.contains(where: { $0.name == company }) {
            company = ""
        }
    }

    // MARK: - السجل

    func loadHistory(api: ApiClient, quiet: Bool = false) async {
        historyGeneration += 1
        let generation = historyGeneration
        if !quiet { historyState = .loading }
        do {
            let items = try await api.history(limit: 200)
            guard generation == historyGeneration else { return }
            history = items
            historyState = .loaded
        } catch {
            if Task.isCancelled { return }
            guard generation == historyGeneration else { return }
            let text = (error as? ApiError)?.message ?? "مش قادر أجيب السجل"
            historyState = .failed(text)
        }
    }

    // MARK: - الفاتورة

    func ticket(api: ApiClient, id: Int, force: Bool = false) async throws -> TicketDetail {
        if !force, let cached = details[id] { return cached }
        let fresh = try await api.ticket(id)
        details[id] = fresh
        return fresh
    }

    func invalidate(_ id: Int) {
        details.removeValue(forKey: id)
    }

    func remember(_ invoice: CreatedInvoice) {
        created[invoice.number] = invoice
        // بنحفظها على الجهاز كمان: لو التطبيق اتقفل ورجع، شاشة «تمت الفاتورة» تفضل كاملة
        if let data = try? JSONEncoder().encode(invoice) {
            UserDefaults.standard.set(data, forKey: InvoicesStore.createdKey(invoice.number))
            // بنحتفظ بآخر ٢٠ فاتورة بس، ومفتاح كل واحدة بيتشال معاها
            var index = UserDefaults.standard.array(forKey: InvoicesStore.createdIndexKey) as? [Int] ?? []
            index.removeAll { $0 == invoice.number }
            index.insert(invoice.number, at: 0)
            if index.count > 20 {
                for old in index.dropFirst(20) {
                    UserDefaults.standard.removeObject(forKey: InvoicesStore.createdKey(old))
                }
                index = Array(index.prefix(20))
            }
            UserDefaults.standard.set(index, forKey: InvoicesStore.createdIndexKey)
        }
    }

    func createdInvoice(_ number: Int) -> CreatedInvoice? {
        if let memory = created[number] { return memory }
        guard let data = UserDefaults.standard.data(forKey: InvoicesStore.createdKey(number)),
              let saved = try? JSONDecoder().decode(CreatedInvoice.self, from: data) else { return nil }
        return saved
    }

    private static let createdIndexKey = "pharmacy_created_index"

    private static func createdKey(_ number: Int) -> String {
        "pharmacy_created_\(number)"
    }
}
