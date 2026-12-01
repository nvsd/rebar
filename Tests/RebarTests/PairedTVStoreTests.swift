import Foundation
import XCTest
@testable import Rebar

final class PairedTVStoreTests: XCTestCase {
    private let familyRoom = PairedTV(serviceName: "Family Room TV", displayName: "Family Room TV", host: "192.168.1.73")
    private let zacksTV = PairedTV(serviceName: "Zack's TV", displayName: "Zack's TV", host: "192.168.1.82")

    func testAddingMultipleTVsPreservesExistingAndActivatesNew() {
        var store = PairedTVStore()
        store.addOrUpdate(zacksTV)
        store.addOrUpdate(familyRoom)

        XCTAssertEqual(store.tvs, [zacksTV, familyRoom])
        XCTAssertEqual(store.activeTV, familyRoom)
    }

    func testSelectingSwitchesActiveTVWithoutDroppingOthers() {
        var store = PairedTVStore(tvs: [zacksTV, familyRoom], activeServiceName: familyRoom.serviceName)

        let selected = store.select(serviceName: zacksTV.serviceName)
        XCTAssertEqual(selected, zacksTV)
        XCTAssertEqual(store.activeTV, zacksTV)
        XCTAssertEqual(store.tvs, [zacksTV, familyRoom])

        XCTAssertNil(store.select(serviceName: "Unknown TV"))
        XCTAssertEqual(store.activeTV, zacksTV)
    }

    func testRePairingUpdatesExistingTVInPlace() {
        var store = PairedTVStore(tvs: [zacksTV, familyRoom], activeServiceName: familyRoom.serviceName)
        let movedZacksTV = PairedTV(serviceName: "Zack's TV", displayName: "Zack's Google TV", host: "192.168.1.99")

        store.addOrUpdate(movedZacksTV)

        XCTAssertEqual(store.tvs, [movedZacksTV, familyRoom])
        XCTAssertEqual(store.activeTV, movedZacksTV)
    }

    func testBonjourPairingUpgradesIPPairedEntryWithoutDuplicating() {
        let ipPaired = PairedTV(serviceName: "192.168.1.73", displayName: "Family Room TV", host: "192.168.1.73")
        var store = PairedTVStore(tvs: [ipPaired, zacksTV], activeServiceName: ipPaired.serviceName)

        store.addOrUpdate(familyRoom)

        XCTAssertEqual(store.tvs, [familyRoom, zacksTV])
        XCTAssertEqual(store.activeTV, familyRoom)
    }

    func testDifferentTVAtReassignedIPIsNotMerged() {
        let bedroom = PairedTV(serviceName: "Bedroom TV", displayName: "Bedroom TV", host: "192.168.1.73")
        var store = PairedTVStore(tvs: [familyRoom], activeServiceName: familyRoom.serviceName)

        store.addOrUpdate(bedroom)

        XCTAssertEqual(store.tvs, [familyRoom, bedroom])
        XCTAssertEqual(store.activeTV, bedroom)
    }

    func testRemovingActiveTVFallsBackToRemainingTV() {
        var store = PairedTVStore(tvs: [zacksTV, familyRoom], activeServiceName: zacksTV.serviceName)

        store.remove(serviceName: zacksTV.serviceName)
        XCTAssertEqual(store.tvs, [familyRoom])
        XCTAssertEqual(store.activeTV, familyRoom)

        store.remove(serviceName: familyRoom.serviceName)
        XCTAssertTrue(store.tvs.isEmpty)
        XCTAssertNil(store.activeTV)
    }

    func testRemovingInactiveTVKeepsActiveTV() {
        var store = PairedTVStore(tvs: [zacksTV, familyRoom], activeServiceName: zacksTV.serviceName)

        store.remove(serviceName: familyRoom.serviceName)

        XCTAssertEqual(store.tvs, [zacksTV])
        XCTAssertEqual(store.activeTV, zacksTV)
    }

    func testUpdateHostOnlyModifiesMatchingTV() {
        var store = PairedTVStore(tvs: [zacksTV, familyRoom], activeServiceName: familyRoom.serviceName)

        XCTAssertTrue(store.updateHost("192.168.1.120", forServiceName: zacksTV.serviceName))
        XCTAssertFalse(store.updateHost("192.168.1.120", forServiceName: zacksTV.serviceName))
        XCTAssertEqual(store.tvs[0].host, "192.168.1.120")
        XCTAssertEqual(store.tvs[1].host, familyRoom.host)
    }

    func testMatchAndPromoteBonjourIdentityForIPPairedTV() {
        let ipPaired = PairedTV(serviceName: "192.168.1.73", displayName: "Family Room TV", host: "192.168.1.73")
        var store = PairedTVStore(tvs: [ipPaired], activeServiceName: ipPaired.serviceName)

        XCTAssertEqual(store.match(serviceName: "Family Room TV", resolvedHost: "192.168.1.73"), ipPaired)

        store.promoteBonjourIdentity(for: "192.168.1.73", newServiceName: "Family Room TV", host: "192.168.1.74")

        XCTAssertEqual(store.tvs, [PairedTV(serviceName: "Family Room TV", displayName: "Family Room TV", host: "192.168.1.74")])
        XCTAssertEqual(store.activeServiceName, "Family Room TV")
    }

    func testMenuTitleDisambiguatesDuplicateDisplayNames() {
        let first = PairedTV(serviceName: "Google TV", displayName: "Google TV", host: "192.168.1.73")
        let second = PairedTV(serviceName: "Google TV (2)", displayName: "Google TV", host: "192.168.1.82")
        let store = PairedTVStore(tvs: [first, second, zacksTV], activeServiceName: first.serviceName)

        XCTAssertEqual(store.menuTitle(for: first), "Google TV (192.168.1.73)")
        XCTAssertEqual(store.menuTitle(for: second), "Google TV (192.168.1.82)")
        XCTAssertEqual(store.menuTitle(for: zacksTV), "Zack's TV")
    }

    func testPersistenceRoundTripAndLegacyMigration() throws {
        let suiteName = "com.zacknovosad.rebar.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy single-TV format and verify migration.
        defaults.set(try JSONEncoder().encode(zacksTV), forKey: PairedTVStore.legacyPairedTVKey)
        var migrated = PairedTVStore.load(from: defaults)
        XCTAssertEqual(migrated.tvs, [zacksTV])
        XCTAssertEqual(migrated.activeTV, zacksTV)
        XCTAssertNil(defaults.data(forKey: PairedTVStore.legacyPairedTVKey))

        // Add a second TV, switch back, and verify persistence across reloads.
        migrated.addOrUpdate(familyRoom)
        migrated.select(serviceName: zacksTV.serviceName)
        migrated.save(to: defaults)

        var reloaded = PairedTVStore.load(from: defaults)
        XCTAssertEqual(reloaded.tvs, [zacksTV, familyRoom])
        XCTAssertEqual(reloaded.activeTV, zacksTV)

        // Removing all TVs clears storage cleanly.
        reloaded.remove(serviceName: zacksTV.serviceName)
        reloaded.remove(serviceName: familyRoom.serviceName)
        reloaded.save(to: defaults)

        let empty = PairedTVStore.load(from: defaults)
        XCTAssertTrue(empty.tvs.isEmpty)
        XCTAssertNil(empty.activeTV)
    }
}
