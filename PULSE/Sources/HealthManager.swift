import Foundation
import HealthKit

/// Reads blood glucose that the Dexcom ONE+ app writes into Apple Health (about 3 h behind).
final class HealthManager {
    private let store = HKHealthStore()
    private let glucose = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!
    private let mgdl = HKUnit(from: "mg/dL")
    var onGlucose: (([[Double]]) -> Void)?
    private(set) var status = "off"

    private var anchor: HKQueryAnchor? {
        get {
            guard let d = UserDefaults.standard.data(forKey: "glucoseAnchor") else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: d)
        }
        set {
            let d = newValue.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            UserDefaults.standard.set(d, forKey: "glucoseAnchor")
        }
    }

    func start() {
        guard HKHealthStore.isHealthDataAvailable() else { status = "unavailable"; return }
        store.requestAuthorization(toShare: nil, read: [glucose]) { [weak self] ok, _ in
            guard let self else { return }
            self.status = ok ? "on" : "denied"
            guard ok else { return }
            self.fetch()
            let obs = HKObserverQuery(sampleType: self.glucose, predicate: nil) { [weak self] _, done, _ in
                self?.fetch(); done()
            }
            self.store.execute(obs)
            self.store.enableBackgroundDelivery(for: self.glucose, frequency: .hourly) { _, _ in }
        }
    }

    func resetAndFetchAll() { anchor = nil; fetch() }

    func fetch(completion: (() -> Void)? = nil) {
        let start = Calendar.current.date(byAdding: .day, value: -365, to: Date())
        let pred = HKQuery.predicateForSamples(withStart: start, end: nil)
        let q = HKAnchoredObjectQuery(type: glucose, predicate: pred, anchor: anchor, limit: HKObjectQueryNoLimit) { [weak self] _, samples, _, newAnchor, _ in
            guard let self else { completion?(); return }
            let rows: [[Double]] = (samples as? [HKQuantitySample] ?? []).map {
                [$0.startDate.timeIntervalSince1970 * 1000, $0.quantity.doubleValue(for: self.mgdl)]
            }
            DispatchQueue.main.async {
                if !rows.isEmpty { self.onGlucose?(rows) }
                self.anchor = newAnchor
                completion?()
            }
        }
        store.execute(q)
    }
}
