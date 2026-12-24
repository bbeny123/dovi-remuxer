extension KeyedDecodingContainer {
    /// Keeps the current default when the key is missing or null.
    func read<Value: Decodable>(_ value: inout Value, _ key: Key) throws {
        if let decoded = try decodeIfPresent(Value.self, forKey: key) { value = decoded }
    }
}
