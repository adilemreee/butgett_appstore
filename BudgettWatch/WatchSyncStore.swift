//
//  WatchSyncStore.swift
//  BudgettWatch
//
//  Receives the snapshot from the iPhone over WatchConnectivity, keeps it in
//  the watch's Documents directory (no app-group requirement) and exposes it
//  to the UI. The phone always wins: it sends the latest snapshot, so the
//  watch never has to read the SwiftData store.
//

import Foundation
import WatchConnectivity
import Observation

@MainActor
@Observable
final class WatchSyncStore: NSObject, WCSessionDelegate {
    static let shared = WatchSyncStore()

    private(set) var snapshot: BudgettSnapshot?

    nonisolated static var localURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("watch-snapshot.json")
    }

    private override init() {
        super.init()
    }

    func activate() {
        loadFromDisk()
        #if DEBUG
        // App Store screenshots: `-screenshotDemo` shows sample data without a paired phone.
        if snapshot == nil, ProcessInfo.processInfo.arguments.contains("-screenshotDemo") {
            snapshot = Self.demoSnapshot()
            return
        }
        #endif
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    #if DEBUG
    private static func demoSnapshot() -> BudgettSnapshot {
        let code = Locale.current.currency?.identifier ?? "TRY"
        let scale: Decimal = code == "TRY" ? 1 : Decimal(string: "0.05")!
        func m(_ value: Decimal) -> Decimal { value * scale }
        let day: TimeInterval = 86_400
        var s = BudgettSnapshot.placeholder
        s.currencyCode = code
        s.todaySpent = m(95)
        s.dailyAverage = m(205)
        s.weekSpent = m(Decimal(string: "1114.99")!)
        s.weekIncome = 0
        s.monthSpent = m(Decimal(string: "1434.99")!)
        s.monthIncome = m(52_000)
        s.days = s.days.map { BudgettSnapshot.Day(date: $0.date, amount: m($0.amount)) }
        if !s.days.isEmpty { s.days[s.days.count - 1].amount = m(95) }
        s.budget = BudgettSnapshot.Budget(name: String(localized: "Aylık limit"), symbol: "chart.pie.fill",
                                          colorHex: "3B5BFF", limit: m(25_000), spent: m(Decimal(string: "1434.99")!),
                                          periodLabel: String(localized: "bu ay"), daysLeft: 23,
                                          dailyAllowance: m(1_024))
        s.recent = [
            .init(title: String(localized: "Filtre kahve"), amount: m(95), isIncome: false, colorHex: "A0785A",
                  symbol: "cup.and.saucer.fill", date: .now),
            .init(title: String(localized: "Öğle yemeği"), amount: m(185), isIncome: false, colorHex: "FF7A3D",
                  symbol: "fork.knife", date: .now.addingTimeInterval(-day)),
            .init(title: String(localized: "Haftalık market"), amount: m(640), isIncome: false, colorHex: "FFA62B",
                  symbol: "cart.fill", date: .now.addingTimeInterval(-2 * day))
        ]
        return s
    }
    #endif

    /// Fallback: whatever the phone delivered last time, still on disk.
    func loadFromDisk() {
        guard let url = Self.localURL,
              let data = try? Data(contentsOf: url),
              let snapshot = SharedStore.decode(data) else { return }
        self.snapshot = snapshot
    }

    /// Asks the phone to record a quick expense/income and replies with success.
    func addTransaction(amount: Decimal, isIncome: Bool, completion: @escaping (Bool) -> Void) {
        guard WCSession.isSupported() else {
            completion(false)
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            completion(false)
            return
        }

        let request = WatchTxnRequest(amount: amount, isIncome: isIncome, date: .now)
        guard let data = SharedStore.encodeTxn(request) else {
            completion(false)
            return
        }

        session.sendMessage([WatchSync.addTxnKey: data], replyHandler: { reply in
            let ok = (reply["success"] as? Bool) ?? false
            DispatchQueue.main.async { completion(ok) }
        }, errorHandler: { _ in
            DispatchQueue.main.async { completion(false) }
        })
    }

    // MARK: - WCSessionDelegate (arrives on a background queue)

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        apply(session.receivedApplicationContext)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        apply(applicationContext)
    }

    nonisolated private func apply(_ payload: [String: Any]) {
        guard let data = payload[WatchSync.snapshotKey] as? Data else { return }

        if let url = Self.localURL {
            try? data.write(to: url, options: .atomic)
        }

        Task { @MainActor in
            self.ingest(data)
        }
    }

    private func ingest(_ data: Data) {
        guard let snapshot = SharedStore.decode(data) else { return }
        self.snapshot = snapshot
    }
}
