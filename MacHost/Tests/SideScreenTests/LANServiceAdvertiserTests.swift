import XCTest
@testable import SideScreen

final class LANServiceAdvertiserTests: XCTestCase {
    private let token = Data(0..<32)

    func testMetadataMatchesAndroidAndNeverPublishesPairingToken() {
        let record = LANServiceRecord(macName: "Studio Mac", display: 2, port: 8892, token: token)
        XCTAssertEqual(LANServiceRecord.serviceType, "_sidescreen-lan._tcp.")
        XCTAssertEqual(record.pairingID, "630dcd2966c4336691125448bbb25b4f")
        XCTAssertEqual(record.serviceName, "Studio Mac - Display 2")
        XCTAssertEqual(record.port, 8892)
        XCTAssertEqual(record.txtRecord.mapValues { String(data: $0, encoding: .utf8)! },
                       ["v": "1", "name": "Studio Mac", "display": "2", "pair": record.pairingID])
        XCTAssertFalse(record.txtRecord.values.contains(token))
    }

    func testUnicodeNamesRespectDNSAndTXTByteLimits() {
        let record = LANServiceRecord(macName: String(repeating: "工作室🖥", count: 40), display: 4, port: 9000, token: token)
        XCTAssertLessThanOrEqual(record.serviceName.utf8.count, 63)
        XCTAssertLessThanOrEqual(record.macName.utf8.count, 120)
        XCTAssertTrue(record.serviceName.hasSuffix(" - Display 4"))
    }

    private final class Publisher: LANServicePublishing {
        var starts = 0
        var stops = 0
        func publish() { starts += 1 }
        func stop() { stops += 1 }
    }

    @MainActor
    func testEachDisplayPublishesItsRealPortAndWithdrawsWhenRemoved() {
        var made: [(LANServiceRecord, Publisher)] = []
        let advertiser = LANServiceAdvertiser { record in
            let publisher = Publisher()
            made.append((record, publisher))
            return publisher
        }
        let first = LANServiceRecord(macName: "Mac", display: 1, port: 8888, token: token)
        let second = LANServiceRecord(macName: "Mac", display: 2, port: 8892, token: token)
        advertiser.update([first, second])
        XCTAssertEqual(Set(made.map { $0.0.port }), [8888, 8892])
        XCTAssertTrue(made.allSatisfy { $0.1.starts == 1 })
        advertiser.update([first, second])
        XCTAssertEqual(made.count, 2) // no publication churn on an unchanged configuration
        advertiser.update([second])
        XCTAssertEqual(made.first { $0.0.display == 1 }?.1.stops, 1)
        XCTAssertEqual(made.first { $0.0.display == 2 }?.1.stops, 0)
        advertiser.stop()
        advertiser.stop()
        XCTAssertTrue(made.allSatisfy { $0.1.stops == 1 })
    }

    @MainActor
    func testChangingPortOrResettingTokenReplacesTheAdvertisement() {
        var made: [Publisher] = []
        let advertiser = LANServiceAdvertiser { _ in
            let publisher = Publisher(); made.append(publisher); return publisher
        }
        advertiser.update([LANServiceRecord(macName: "Mac", display: 1, port: 8888, token: token)])
        advertiser.update([LANServiceRecord(macName: "Mac", display: 1, port: 9000, token: token)])
        advertiser.update([LANServiceRecord(macName: "Mac", display: 1, port: 9000, token: Data(repeating: 1, count: 32))])
        XCTAssertEqual(made.count, 3)
        XCTAssertEqual(made.map(\.stops), [1, 1, 0])
        advertiser.stop()
    }
}
