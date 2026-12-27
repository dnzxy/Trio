import Foundation
import Security
import WatchKit

/// Trio on Watch uploads its own records to Nightscout while it holds the pump: readings, doses and carbs from each
/// record batch it sends the phone, and each loop as a device status (`WatchLoanNightscout` builds them as the phone
/// does).
///
/// The uploads go through a background `URLSession`. watchOS gives an app woken briefly in the background (a sensor
/// reading) no network of its own: an ordinary request fails at once with -1009, on cellular every time (test #312,
/// 17 December, with dev's own watch reading upload). A background session hands the upload to the system, which
/// sends it when it can, also while Trio is suspended. It can be minutes late; nothing waits on the app being awake.
///
/// Nightscout matches treatments on `created_at` + `eventType` + `id` and readings on their date, so a batch the
/// phone asks for again, or the phone's own upload after the loan, lands on the same entries. Device statuses have no
/// such match, so each loop is uploaded once, by its time.
final class WatchLoanNightscoutUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = WatchLoanNightscoutUploader()

    static let sessionIdentifier = "org.nightscout.trio.watch.loan-nightscout"
    private static let keychainService = "org.nightscout.trio.watch.nightscout"
    private static let keychainAccount = "trio-on-watch"
    private static let uploadedBatchesKey = "WatchLoanNightscoutUploader.uploadedBatches"
    private static let lastDeviceStatusKey = "WatchLoanNightscoutUploader.lastDeviceStatus"
    private static let treatmentsUploadedKey = "WatchLoanNightscoutUploader.treatmentsUploadedAt"
    private static let keptBatchIDs = 200

    private let lock = NSLock()
    private var access: WatchLoanSnapshot.NightscoutAccess?
    private var accessRead = false
    /// Set by `handleSessionEvents`, called once the session has delivered everything it had queued for the app.
    private var finishEvents: [() -> Void] = []

    /// One session per identifier and process: created once, under its own lock.
    private let sessionLock = NSLock()
    private var madeSession: URLSession?
    private var session: URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let madeSession { return madeSession }
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        let made = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        madeSession = made
        return made
    }

    private static let folder: URL = {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrioOnWatchNightscout", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Which way the last upload went, from its metrics: "via cellular", "via Wi-Fi or the iPhone", ", low data",
    /// "no connection made" (as in PR #1943's reading upload log).
    private var lastPath = "network not known yet"

    // MARK: - Access

    /// From the loan's snapshot at the start; nil at its end, or when the phone doesn't upload.
    func setAccess(_ new: WatchLoanSnapshot.NightscoutAccess?) {
        lock.lock()
        defer { lock.unlock() }
        readAccessIfNeeded()
        accessRead = true
        guard new != access else { return }
        access = new
        Self.saveAccess(new)
        WatchLogger.shared.info(
            .data,
            new == nil ? "Nightscout: Trio on Watch doesn't upload" :
                "Nightscout: Trio on Watch uploads while it holds the pump\(new?.uploadGlucose == true ? ", readings too" : "")"
        )
    }

    private func currentAccess() -> WatchLoanSnapshot.NightscoutAccess? {
        lock.lock()
        defer { lock.unlock() }
        readAccessIfNeeded()
        return access
    }

    // MARK: - Uploads

    /// A record batch's readings, doses and carbs; a batch already uploaded (sent again to the phone) is skipped.
    func upload(_ batch: WatchLoanRecordBatch) {
        guard let access = currentAccess() else { return }
        guard markUploaded(batch.batchID) else { return }
        let treatments = WatchLoanNightscout.treatments(from: batch)
        if !treatments.isEmpty {
            enqueue(
                treatments,
                path: "/api/v1/treatments.json",
                access: access,
                what: "\(treatments.count) treatment(s)",
                batchID: batch.batchID
            )
        }
        if access.uploadGlucose, !batch.glucose.isEmpty {
            enqueue(batch.glucose, path: "/api/v1/entries.json", access: access, what: "\(batch.glucose.count) reading(s)")
        }
    }

    /// One loop, once.
    func upload(_ status: WatchLoanNightscout.DeviceStatus) {
        guard let access = currentAccess() else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastDeviceStatusKey) as? Date
        guard last.map({ status.createdAt > $0 }) ?? true else { return }
        UserDefaults.standard.set(status.createdAt, forKey: Self.lastDeviceStatusKey)
        enqueue(status, path: "/api/v1/devicestatus.json", access: access, what: "device status")
    }

    /// - Parameter batchID: for a batch's treatments: noted once Nightscout took them (`treatmentsUploadedAt`).
    private func enqueue<Body: Encodable>(
        _ body: Body,
        path: String,
        access: WatchLoanSnapshot.NightscoutAccess,
        what: String,
        batchID: UUID? = nil
    ) {
        // under the site's own path, for a Nightscout hosted below one
        guard var components = URLComponents(url: access.url, resolvingAgainstBaseURL: false) else { return }
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return }
        do {
            let data = try JSONCoding.encoder.encode(body)
            let file = Self.folder.appendingPathComponent(UUID().uuidString + ".json")
            try data.write(to: file, options: .completeFileProtectionUntilFirstUserAuthentication)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.addValue("application/json", forHTTPHeaderField: "Content-Type")
            request.addValue(access.secretHash, forHTTPHeaderField: "api-secret")
            let task = session.uploadTask(with: request, fromFile: file)
            // the body file is removed once the task ends; the description names it and what it carries
            task.taskDescription = [file.lastPathComponent, what, batchID?.uuidString].compactMap { $0 }.joined(separator: "|")
            task.resume()
            WatchLogger.shared.info(.data, "Nightscout: \(what) handed to the system for upload")
        } catch {
            WatchLogger.shared.warning(.data, "Nightscout: \(what) not queued", error: error)
        }
    }

    /// False when this batch was uploaded before.
    private func markUploaded(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var ids = UserDefaults.standard.stringArray(forKey: Self.uploadedBatchesKey) ?? []
        guard !ids.contains(id.uuidString) else { return false }
        ids.append(id.uuidString)
        UserDefaults.standard.set(Array(ids.suffix(Self.keptBatchIDs)), forKey: Self.uploadedBatchesKey)
        return true
    }

    // MARK: - Session events

    /// watchOS wakes the app with this when the session has news; it is completed once the session says it has
    /// delivered everything (`urlSessionDidFinishEvents`).
    func handleSessionEvents(_ task: WKURLSessionRefreshBackgroundTask, completion: @escaping () -> Void) {
        guard task.sessionIdentifier == Self.sessionIdentifier else {
            completion()
            return
        }
        lock.lock()
        finishEvents.append(completion)
        lock.unlock()
        // reconnects to the session, which then calls its delegate
        _ = session
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let summary: String
        if let transaction = metrics.transactionMetrics.last(where: { $0.connectStartDate != nil }) ?? metrics.transactionMetrics.last {
            let way = transaction.isCellular ? "via cellular" : "via Wi-Fi or the iPhone"
            let lowData = transaction.isConstrained ? ", low data" : ""
            summary = transaction.responseStartDate == nil ? "\(way)\(lowData), no answer" : "\(way)\(lowData)"
        } else {
            summary = "no connection made"
        }
        lock.lock()
        lastPath = summary
        lock.unlock()
    }

    private var pathSummary: String {
        lock.lock()
        defer { lock.unlock() }
        return lastPath
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let parts = (task.taskDescription ?? "").split(separator: "|", maxSplits: 2).map(String.init)
        if let name = parts.first, !name.isEmpty {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name))
        }
        let what = parts.count > 1 ? parts[1] : "upload"
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if let error {
            WatchLogger.shared.warning(.data, "Nightscout: \(what) failed · \(pathSummary)", error: URLError((error as? URLError)?.code ?? .unknown))
        } else if let status, !(200 ..< 300).contains(status) {
            WatchLogger.shared.warning(.data, "Nightscout: \(what) answered \(status) · \(pathSummary)")
        } else {
            WatchLogger.shared.info(.data, "Nightscout: \(what) uploaded · \(pathSummary)")
            if parts.count > 2, let batchID = UUID(uuidString: parts[2]) { Self.noteTreatmentsUploaded(batchID, at: Date()) }
        }
    }

    /// When Nightscout took a batch's doses and carbs from the watch; nil when it hasn't (yet). For the remote
    /// treatment guard (`WatchLoanRecordStore.remoteGuardRecords`).
    static func treatmentsUploadedAt(_ batchID: UUID) -> Date? {
        let uploaded = UserDefaults.standard.dictionary(forKey: treatmentsUploadedKey) as? [String: Double]
        return uploaded?[batchID.uuidString].map(Date.init(timeIntervalSince1970:))
    }

    private static let uploadedLock = NSLock()

    private static func noteTreatmentsUploaded(_ batchID: UUID, at date: Date) {
        uploadedLock.lock()
        defer { uploadedLock.unlock() }
        var uploaded = UserDefaults.standard.dictionary(forKey: treatmentsUploadedKey) as? [String: Double] ?? [:]
        uploaded[batchID.uuidString] = date.timeIntervalSince1970
        // the newest are the ones still pending with the phone
        if uploaded.count > keptBatchIDs {
            let newest = uploaded.sorted { $0.value > $1.value }.prefix(keptBatchIDs)
            uploaded = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(uploaded, forKey: treatmentsUploadedKey)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession _: URLSession) {
        lock.lock()
        let finish = finishEvents
        finishEvents = []
        lock.unlock()
        DispatchQueue.main.async { finish.forEach { $0() } }
    }

    // MARK: - Keychain

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }

    /// Before the watch's first unlock after a restart the keychain refuses the read; it is tried again next time.
    private func readAccessIfNeeded() {
        guard !accessRead else { return }
        var request = Self.query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        guard status != errSecInteractionNotAllowed else { return }
        accessRead = true
        if status == errSecSuccess, let data = item as? Data {
            access = try? JSONDecoder().decode(WatchLoanSnapshot.NightscoutAccess.self, from: data)
        }
    }

    private static func saveAccess(_ access: WatchLoanSnapshot.NightscoutAccess?) {
        SecItemDelete(query as CFDictionary)
        guard let access, let data = try? JSONEncoder().encode(access) else { return }
        var item = query
        item[kSecValueData as String] = data
        // read during background sensor wakes, also while locked
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            WatchLogger.shared.warning(.data, "Nightscout: Trio on Watch couldn't save its Nightscout access (keychain status \(status))")
        }
    }
}
