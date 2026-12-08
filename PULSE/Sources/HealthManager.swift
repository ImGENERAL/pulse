import Foundation
import HealthKit

/// Apple Health: Dexcom ONE+ glucose (about 3 h behind), workouts and steps.
/// Permission is asked only while the app is on screen (asking during launch can fail silently).
final class HealthManager {
    private let store = HKHealthStore()
    private let glucose = HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!
    private let steps = HKQuantityType.quantityType(forIdentifier: .stepCount)!
    private let mgdl = HKUnit(from: "mg/dL")
    var onGlucose: (([[Double]]) -> Void)?
    var onWorkouts: (([[String: Any]]) -> Void)?
    var onSteps: (([String: Double]) -> Void)?
    var onStatus: (([String: Any]) -> Void)?
    private var observing = false

    private let d = UserDefaults.standard
    private(set) var lastError = ""
    private var asked: Bool { get { d.bool(forKey: "hkAsked") } set { d.set(newValue, forKey: "hkAsked") } }
    private var total: Int { get { d.integer(forKey: "hkTotal") } set { d.set(newValue, forKey: "hkTotal") } }
    private var newest: Double { get { d.double(forKey: "hkNewest") } set { d.set(newValue, forKey: "hkNewest") } }
    private var lastQuery: Double = 0
    private var lastBatch = 0

    private var anchor: HKQueryAnchor? {
        get {
            guard let data = d.data(forKey: "glucoseAnchor2") else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        }
        set {
            let data = newValue.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
            d.set(data, forKey: "glucoseAnchor2")
        }
    }

    func status() -> [String: Any] {
        ["available": HKHealthStore.isHealthDataAvailable(), "asked": asked, "error": lastError,
         "total": total, "newest": newest, "lastQuery": lastQuery, "lastBatch": lastBatch]
    }

    private func publish() { DispatchQueue.main.async { self.onStatus?(self.status()) } }

    /// Call when the app is active (scene active, page ready, or the user taps Connect).
    func connect(force: Bool = false) {
        guard HKHealthStore.isHealthDataAvailable() else { lastError = "Apple Health is not available on this device."; publish(); return }
        let read: Set<HKObjectType> = [glucose, steps, HKObjectType.workoutType()]
        store.requestAuthorization(toShare: nil, read: read) { [weak self] ok, err in
            guard let self else { return }
            self.asked = true
            self.lastError = err?.localizedDescription ?? (ok ? "" : "Permission request failed.")
            self.publish()
            guard ok else { return }
            if force { self.anchor = nil }
            self.fetchAll()
            self.startObserving()
        }
    }

    private func startObserving() {
        guard !observing else { return }
        observing = true
        let obs = HKObserverQuery(sampleType: glucose, predicate: nil) { [weak self] _, done, _ in
            self?.fetchGlucose(); done()
        }
        store.execute(obs)
        store.enableBackgroundDelivery(for: glucose, frequency: .hourly) { _, _ in }
    }

    func fetchAll(completion: (() -> Void)? = nil) {
        guard asked else { completion?(); return }
        let g = DispatchGroup()
        g.enter(); fetchGlucose { g.leave() }
        g.enter(); fetchWorkouts { g.leave() }
        g.enter(); fetchSteps { g.leave() }
        g.notify(queue: .main) { completion?() }
    }

    func fetchGlucose(completion: (() -> Void)? = nil) {
        let start = Calendar.current.date(byAdding: .day, value: -180, to: Date())
        let pred = HKQuery.predicateForSamples(withStart: start, end: nil)
        let q = HKAnchoredObjectQuery(type: glucose, predicate: pred, anchor: anchor, limit: HKObjectQueryNoLimit) { [weak self] _, samples, _, newAnchor, err in
            guard let self else { completion?(); return }
            let rows: [[Double]] = (samples as? [HKQuantitySample] ?? []).map {
                [$0.startDate.timeIntervalSince1970 * 1000, $0.quantity.doubleValue(for: self.mgdl)]
            }
            DispatchQueue.main.async {
                self.lastQuery = Date().timeIntervalSince1970 * 1000
                self.lastBatch = rows.count
                if let err { self.lastError = err.localizedDescription }
                if !rows.isEmpty {
                    self.total += rows.count
                    self.newest = max(self.newest, rows.map { $0[0] }.max() ?? 0)
                    self.onGlucose?(rows)
                }
                if err == nil { self.anchor = newAnchor }
                self.publish()
                completion?()
            }
        }
        store.execute(q)
    }

    private func fetchWorkouts(completion: @escaping () -> Void) {
        let start = Calendar.current.date(byAdding: .day, value: -90, to: Date())
        let pred = HKQuery.predicateForSamples(withStart: start, end: nil)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        let q = HKSampleQuery(sampleType: .workoutType(), predicate: pred, limit: 300, sortDescriptors: [sort]) { [weak self] _, samples, _ in
            let items: [[String: Any]] = (samples as? [HKWorkout] ?? []).map { w in
                var o: [String: Any] = ["start": w.startDate.timeIntervalSince1970 * 1000, "end": w.endDate.timeIntervalSince1970 * 1000,
                                        "type": HealthManager.name(w.workoutActivityType), "source": w.sourceRevision.source.name]
                if let kcal = w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) { o["kcal"] = kcal }
                return o
            }
            DispatchQueue.main.async { if !items.isEmpty { self?.onWorkouts?(items) }; completion() }
        }
        store.execute(q)
    }

    private func fetchSteps(completion: @escaping () -> Void) {
        let cal = Calendar.current
        let anchorDate = cal.startOfDay(for: Date())
        let start = cal.date(byAdding: .day, value: -60, to: anchorDate)!
        let q = HKStatisticsCollectionQuery(quantityType: steps, quantitySamplePredicate: HKQuery.predicateForSamples(withStart: start, end: nil),
                                            options: .cumulativeSum, anchorDate: anchorDate, intervalComponents: DateComponents(day: 1))
        q.initialResultsHandler = { [weak self] _, res, _ in
            var out: [String: Double] = [:]
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
            res?.enumerateStatistics(from: start, to: Date()) { s, _ in
                if let v = s.sumQuantity()?.doubleValue(for: .count()), v > 0 { out[f.string(from: s.startDate)] = v.rounded() }
            }
            DispatchQueue.main.async { if !out.isEmpty { self?.onSteps?(out) }; completion() }
        }
        store.execute(q)
    }

    static func name(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "Weightlifting"
        case .running: return "Running"
        case .walking: return "Walking"
        case .cycling: return "Cycling"
        case .swimming: return "Swimming"
        case .highIntensityIntervalTraining: return "HIIT"
        case .soccer: return "Football"
        case .basketball: return "Basketball"
        case .tennis: return "Tennis"
        case .yoga: return "Yoga"
        case .elliptical: return "Elliptical"
        case .rowing: return "Rowing"
        case .crossTraining: return "Cross training"
        case .coreTraining: return "Core training"
        case .stairClimbing, .stairs: return "Stairs"
        case .boxing, .kickboxing, .martialArts: return "Combat sports"
        case .hiking: return "Hiking"
        default: return "Workout"
        }
    }
}
