import DoviRemuxerCore

func checkCaches() throws {
    var cache = LRUCache<Int, String>(capacity: 1000)
    for index in 0..<1000 { cache[index] = String(index) }
    try expect(cache[0] == "0", "A cache hit refreshes the entry's recency")
    cache[1000] = "new"
    try expect(cache[1] == nil && cache[0] == "0" && cache[999] == "999" && cache[1000] == "new",
               "The 1001st entry evicts the least recently used value, retaining at most 1000")
    cache[0] = "updated"; cache[1000] = nil; cache[1001] = "replacement"
    try expect(cache[0] == "updated" && cache[2] == "2" && cache[1000] == nil && cache[1001] == "replacement",
               "Updating an existing entry and deleting a value do not evict other cached values")
}
