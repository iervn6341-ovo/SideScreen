import Foundation

let studio = PairedMac(host: "192.168.1.2", port: 54321, token: Data(repeating: 1, count: 32), name: "Mac")
let laptop = PairedMac(host: "192.168.1.3", port: 54321, token: Data(repeating: 2, count: 32), name: "Mac")
let secondDisplay = PairedMac(host: studio.host, port: 54325, token: studio.token, name: "Mac")
let saved = PairedMac.remembering(laptop, in: PairedMac.remembering(studio, in: []))
precondition(saved == [laptop, studio])
precondition(PairedMac.remembering(studio, in: saved) == [studio, laptop])
let updated = studio.usingHost("192.168.1.50")
precondition(PairedMac.remembering(updated, in: [studio, secondDisplay, laptop]) == [updated, secondDisplay, laptop])
let encoded = try JSONEncoder().encode(saved)
let decoded = try JSONDecoder().decode([PairedMac].self, from: encoded)
precondition(decoded == saved)
print("Passed: multiple Macs, switching, address refresh, distinct displays, and history serialization.")
