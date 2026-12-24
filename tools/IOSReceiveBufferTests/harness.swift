let legacy = CommandLine.arguments.dropFirst().first == "legacy"
var buffer = Data([0x7a])
let packet = Data(repeating: 0x55, count: 128 * 1024)
for i in 0..<8192 {
    buffer.append(packet)
    // Leave one byte unread to exercise coalesced/fragmented TCP messages.
    if legacy { buffer.removeFirst(packet.count) }
    else { StreamReceiveBufferStorage.discardPrefix(packet.count, from: &buffer) }
    precondition(buffer.count == 1 && buffer.first == 0x55)
    if !legacy { precondition(buffer.startIndex < StreamReceiveBufferStorage.compactAfter) }
    if i % 2048 == 0 { print("bytesProcessed=\((i+1)*packet.count) unread=\(buffer.count) sliceStart=\(buffer.startIndex)") }
}
if !legacy {
    StreamReceiveBufferStorage.discardPrefix(1, from: &buffer)
    precondition(buffer.isEmpty && buffer.startIndex == 0)
}
print("PASS: 1 GiB processed, unread bytes preserved; mode=\(legacy ? "legacy" : "fixed")")
