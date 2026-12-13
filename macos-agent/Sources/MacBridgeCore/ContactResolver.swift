import Contacts
import Foundation

/// 通讯录授权的当前结果。已允许和「仅限部分联系人」都能解析已授权范围内的姓名。
public enum ContactsAccess: Sendable, Equatable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    public static func current() -> ContactsAccess {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined: return .notDetermined
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }

    public var canReadNames: Bool {
        switch self {
        case .authorized, .limited: return true
        case .notDetermined, .denied, .restricted: return false
        }
    }
}

/// 通讯录查询的一次结果。失败不会被当成「已经加载完成」。
enum ContactIndexLoad: Sendable {
    case unauthorized
    case failed
    case ready(phones: [String: String], emails: [String: String])
}

/// 用通讯录把短信/来电里的手机号或邮箱解析成人名。结果只缓存在内存中。
/// 初始化与查询只读取授权状态，不会弹出权限对话框；未授权或查询失败时返回 nil。
/// 瞬时失败不会把空索引锁死；成功结果保留 5 分钟，权限从非授权变为已授权时立即重载。
public final class ContactResolver: @unchecked Sendable {
    private struct Index {
        var phones: [String: String]
        var emails: [String: String]
    }

    private let lock = NSLock()
    private let cacheTTL: TimeInterval
    private let failureBackoff: TimeInterval
    private let now: @Sendable () -> Date
    private let isAuthorizedCheck: @Sendable () -> Bool
    private let loader: (@Sendable () -> ContactIndexLoad)?

    private var didLoad = false
    private var loadedAt: Date?
    private var retryNotBefore: Date?
    private var sawUnauthorized = false
    private var index = Index(phones: [:], emails: [:])

    public init() {
        self.cacheTTL = 5 * 60
        self.failureBackoff = 15
        self.now = { Date() }
        self.isAuthorizedCheck = ContactResolver.isAuthorized
        self.loader = nil
    }

    /// 测试用：注入时钟、授权状态和加载结果，避免依赖系统通讯录。
    init(
        cacheTTL: TimeInterval,
        failureBackoff: TimeInterval,
        now: @escaping @Sendable () -> Date,
        isAuthorized: @escaping @Sendable () -> Bool,
        loader: @escaping @Sendable () -> ContactIndexLoad
    ) {
        self.cacheTTL = cacheTTL
        self.failureBackoff = failureBackoff
        self.now = now
        self.isAuthorizedCheck = isAuthorized
        self.loader = loader
    }

    /// 解析手机号或邮箱。未授权、被拒绝、号码为空或查询失败时返回 nil。
    public func name(for handle: String) -> String? {
        let query = Self.classify(handle)
        guard query.isQueryable else { return nil }

        if !isAuthorizedCheck() {
            lock.lock()
            sawUnauthorized = true
            lock.unlock()
            return nil
        }

        if shouldAttemptLoad() {
            let result = loader?() ?? loadIndex()
            let moment = now()
            lock.lock()
            switch result {
            case .unauthorized:
                sawUnauthorized = true
            case .failed:
                // 不把 didLoad 置真，否则一次瞬时错误会让整个运行期都无法再解析。
                retryNotBefore = moment.addingTimeInterval(failureBackoff)
            case .ready(let phones, let emails):
                index = Index(phones: phones, emails: emails)
                didLoad = true
                loadedAt = moment
                sawUnauthorized = false
                retryNotBefore = nil
            }
            lock.unlock()
        }

        lock.lock()
        defer { lock.unlock() }
        guard didLoad else { return nil }
        if let email = query.email, let name = index.emails[email] {
            return name
        }
        for key in query.phoneKeys {
            if let name = index.phones[key] {
                return name
            }
        }
        return nil
    }

    /// 供未来菜单栏或设置页主动申请通讯录权限。查询路径不会调用此方法。
    public func requestAccessIfNeeded() {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else {
            return
        }
        Task { @MainActor in
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
    }

    /// 去掉非数字字符后，保留完整号码以及后 11 位、后 10 位，供归一化匹配。
    static func normalizedPhoneKeys(_ raw: String) -> [String] {
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        guard digits.count >= 4 else { return [] }
        var keys: [String] = []
        func append(_ key: String) {
            if !keys.contains(key) {
                keys.append(key)
            }
        }
        append(digits)
        if digits.count >= 11 {
            append(String(digits.suffix(11)))
        }
        if digits.count >= 10 {
            append(String(digits.suffix(10)))
        }
        return keys
    }

    static func normalizedEmail(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.contains("@"), !trimmed.hasPrefix("@"), !trimmed.hasSuffix("@") else {
            return nil
        }
        return trimmed
    }

    private struct HandleQuery {
        var phoneKeys: [String]
        var email: String?
        var isQueryable: Bool { email != nil || !phoneKeys.isEmpty }
    }

    private static func classify(_ raw: String) -> HandleQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return HandleQuery(phoneKeys: [], email: nil)
        }
        if trimmed.contains("@") {
            return HandleQuery(phoneKeys: [], email: normalizedEmail(trimmed))
        }
        return HandleQuery(phoneKeys: normalizedPhoneKeys(trimmed), email: nil)
    }

    private func shouldAttemptLoad() -> Bool {
        let moment = now()
        lock.lock()
        defer { lock.unlock() }
        if sawUnauthorized {
            return true
        }
        let coolingDown = retryNotBefore.map { moment < $0 } ?? false
        if !didLoad {
            return !coolingDown
        }
        guard let loadedAt else { return !coolingDown }
        if moment.timeIntervalSince(loadedAt) < cacheTTL {
            return false
        }
        return !coolingDown
    }

    private static func isAuthorized() -> Bool {
        ContactsAccess.current().canReadNames
    }

    private func loadIndex() -> ContactIndexLoad {
        guard isAuthorizedCheck() else { return .unauthorized }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactMiddleNameKey as CNKeyDescriptor,
            CNContactNamePrefixKey as CNKeyDescriptor,
            CNContactNameSuffixKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        var phones: [String: String] = [:]
        var emails: [String: String] = [:]
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                guard let displayName = Self.formatName(contact) else { return }
                for labeled in contact.phoneNumbers {
                    for key in Self.normalizedPhoneKeys(labeled.value.stringValue) where phones[key] == nil {
                        phones[key] = displayName
                    }
                }
                for labeled in contact.emailAddresses {
                    let value = String(labeled.value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard value.contains("@"), emails[value] == nil else { continue }
                    emails[value] = displayName
                }
            }
        } catch {
            return .failed
        }
        return .ready(phones: phones, emails: emails)
    }

    private static func formatName(_ contact: CNContact) -> String? {
        if let formatted = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !formatted.isEmpty {
            return formatted
        }
        let nickname = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nickname.isEmpty {
            return nickname
        }
        let organization = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !organization.isEmpty {
            return organization
        }
        return nil
    }
}
