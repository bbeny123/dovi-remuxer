package struct LRUCache<Key: Hashable, Value> {
    private struct Entry {
        let value: Value
        var access: Int
    }
    private let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var access = 0

    package init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    package var isEmpty: Bool { entries.isEmpty }

    package subscript(key: Key) -> Value? {
        mutating get {
            guard var entry = entries[key] else { return nil }
            access += 1; entry.access = access; entries[key] = entry
            return entry.value
        }
        set {
            guard let newValue else { entries.removeValue(forKey: key); return }
            access += 1; entries[key] = Entry(value: newValue, access: access)
            if entries.count > capacity, let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
    }
}
