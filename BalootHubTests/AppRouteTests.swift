import XCTest
import BalootEngine
@testable import BalootHub

final class AppRouteTests: XCTestCase {
    func testWhatToPlayTrainerRouteCarriesGameMode() {
        let sunRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .sun
        )
        let hokumRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .hokum
        )

        XCTAssertNotEqual(sunRoute, hokumRoute)
        XCTAssertEqual(
            sunRoute,
            .whatToPlayTrainer(
                seed: 123,
                seedBase: nil,
                difficulty: .medium,
                focusKind: .openingLead,
                gameMode: .sun,
                trumpSuit: nil
            )
        )
    }

    func testWhatToPlayTrainerRouteCarriesTrumpSuit() {
        let heartsRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            difficulty: .hard,
            focusKind: .trumpPressure,
            gameMode: .hokum,
            trumpSuit: .hearts
        )
        let spadesRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            difficulty: .hard,
            focusKind: .trumpPressure,
            gameMode: .hokum,
            trumpSuit: .spades
        )

        XCTAssertNotEqual(heartsRoute, spadesRoute)
        XCTAssertEqual(
            heartsRoute,
            .whatToPlayTrainer(
                seed: 123,
                seedBase: nil,
                difficulty: .hard,
                focusKind: .trumpPressure,
                gameMode: .hokum,
                trumpSuit: .hearts
            )
        )
    }

    func testWhatToPlayTrainerRouteCarriesTargetCount() {
        let shortRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            seedBase: 100,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .sun,
            targetCount: 3
        )
        let longRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            seedBase: 101,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .sun,
            targetCount: 5
        )

        XCTAssertNotEqual(shortRoute, longRoute)
        XCTAssertEqual(
            longRoute,
            .whatToPlayTrainer(
                seed: 123,
                seedBase: 101,
                difficulty: .medium,
                focusKind: .openingLead,
                gameMode: .sun,
                trumpSuit: nil,
                targetCount: 5
            )
        )
    }

    func testWhatToPlayTrainerRouteCarriesSessionSource() {
        let roundReviewRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            seedBase: 100,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .sun,
            targetCount: 3,
            sessionSource: .roundReview
        )
        let challengeRoute = AppRoute.whatToPlayTrainer(
            seed: 123,
            seedBase: 100,
            difficulty: .medium,
            focusKind: .openingLead,
            gameMode: .sun,
            targetCount: 3,
            sessionSource: .challenge
        )

        XCTAssertNotEqual(roundReviewRoute, challengeRoute)
        XCTAssertEqual(
            challengeRoute,
            .whatToPlayTrainer(
                seed: 123,
                seedBase: 100,
                difficulty: .medium,
                focusKind: .openingLead,
                gameMode: .sun,
                trumpSuit: nil,
                targetCount: 3,
                sessionSource: .challenge
            )
        )
    }

    func testBalootPlusRouteIsStable() {
        XCTAssertEqual(AppRoute.balootPlus, .balootPlus)
    }

    @MainActor
    func testPracticeRecommendationNavigationOpensSeededWhatToPlayTrainer() {
        let appEnvironment = AppEnvironment()
        let recommendation = RoundPracticeRecommendation(
            priority: .play,
            difficulty: .expert,
            scenarioSeed: 987_654,
            suggestedScenarioCount: 5,
            focusKind: .narrowChoice,
            gameMode: .sun,
            trumpSuit: .spades,
            title: "تدرب على وش تلعب؟",
            detail: "اختبار"
        )

        appEnvironment.openPracticeRecommendation(recommendation, from: .catalog)

        XCTAssertEqual(appEnvironment.selectedTab, .catalog)
        XCTAssertEqual(appEnvironment.catalogPath, [
            .whatToPlayTrainer(
                seed: 987_654,
                seedBase: nil,
                difficulty: .expert,
                focusKind: .narrowChoice,
                gameMode: .sun,
                trumpSuit: .spades,
                targetCount: 5
            )
        ])
        XCTAssertTrue(appEnvironment.homePath.isEmpty)
        XCTAssertTrue(appEnvironment.scorekeeperPath.isEmpty)
        XCTAssertTrue(appEnvironment.historyPath.isEmpty)
    }

    @MainActor
    func testOpeningTabRootClearsOnlyTheDestinationPath() {
        let environment = AppEnvironment()
        environment.navigate(to: .onlineBaloot, tab: .home)
        environment.navigate(to: .scorekeeperNewSession, tab: .scorekeeper)
        environment.navigate(to: .gameDetails(slug: "baloot-classic"), tab: .catalog)

        environment.openTabRoot(.scorekeeper)

        XCTAssertEqual(environment.selectedTab, .scorekeeper)
        XCTAssertTrue(environment.scorekeeperPath.isEmpty)
        XCTAssertEqual(environment.homePath, [.onlineBaloot])
        XCTAssertEqual(environment.catalogPath, [.gameDetails(slug: "baloot-classic")])
    }
}

@MainActor
final class OnlineBalootRoomTests: XCTestCase {
    func testDelayedRefreshCannotRestoreRoomAfterLeave() async {
        let refreshStarted = expectation(description: "Poll started")
        var pendingRefresh: CheckedContinuation<Void, Never>?
        let model = OnlineBalootModel { request in
            let path = try XCTUnwrap(request.url?.path)
            if request.httpMethod == "GET" {
                await withCheckedContinuation {
                    pendingRefresh = $0
                    refreshStarted.fulfill()
                }
                return try Self.response(request, json: Self.room(revision: 1))
            }
            if path.hasSuffix("/leave") {
                return try Self.response(request, json: #"{"closed":true}"#)
            }
            return try Self.response(request, json: Self.room(revision: 1, includesToken: true))
        }

        await model.enter(name: "لاعب", code: nil)
        XCTAssertEqual(model.room?.revision, 1)
        let poll = Task { await model.refresh() }
        await fulfillment(of: [refreshStarted], timeout: 2)
        await model.action("leave")
        XCTAssertNil(model.room)
        pendingRefresh?.resume()
        await poll.value
        XCTAssertNil(model.room)
        XCTAssertNil(model.error)
    }

    func testStaleMoveRefreshesOnceAndKeepsNoticeVisible() async {
        var requestedMoves = 0
        var refreshRequests = 0
        let model = OnlineBalootModel { request in
            let path = try XCTUnwrap(request.url?.path)
            if path.hasSuffix("/action") {
                requestedMoves += 1
                return try Self.response(request, status: 409, json: #"{"error":"stale_revision"}"#)
            }
            if request.httpMethod == "GET" {
                refreshRequests += 1
                return try Self.response(request, json: Self.room(revision: 2))
            }
            return try Self.response(request, json: Self.room(revision: 1, includesToken: true))
        }

        await model.enter(name: "لاعب", code: nil)
        await model.action("action", index: 0)
        XCTAssertEqual(requestedMoves, 1)
        XCTAssertEqual(refreshRequests, 1)
        XCTAssertEqual(model.room?.revision, 2)
        let moveNotice = model.error
        XCTAssertNotNil(moveNotice)
        await model.refresh()
        XCTAssertEqual(model.error, moveNotice)
        XCTAssertEqual(requestedMoves, 1)
    }

    func testOlderSnapshotCannotRollBackCurrentRoom() async {
        let model = OnlineBalootModel { request in
            if request.httpMethod == "GET" {
                return try Self.response(request, json: Self.room(revision: 2))
            }
            return try Self.response(request, json: Self.room(revision: 3, includesToken: true))
        }

        await model.enter(name: "لاعب", code: nil)
        await model.refresh()
        XCTAssertEqual(model.room?.revision, 3)
    }

    func testRoomHandUsesTheServerLegalMoveAndRendersTheRightCard() throws {
        let data = Data("""
        {
          "phase":"playing","round":1,"playerID":"local","completedTricks":2,
          "players":[{"id":"local","name":"أحمد","seat":0,"teamID":"a","count":2}],
          "hand":[{"id":"4DF1B369-9924-4ADE-9220-8B91CF074F3C","label":"A♥"},
                  {"id":"BAACB702-7F38-46DA-BB70-D909BCBCDECD","label":"K♠"}],
          "actions":[{"id":4,"label":"أحمد لعب A♥"}],"bidding":[],"table":[]
        }
        """.utf8)
        let game = try JSONDecoder().decode(OnlineGame.self, from: data)
        let legal = try XCTUnwrap(game.hand.first)
        let unavailable = try XCTUnwrap(game.hand.last)

        XCTAssertEqual(legal.playingCard?.displayLabel, "A♥")
        XCTAssertEqual(game.action(for: legal)?.id, 4)
        XCTAssertNil(game.action(for: unavailable))
    }

    private static func room(revision: Int, includesToken: Bool = false) -> String {
        let token = includesToken ? #""token":"test-session","# : ""
        return """
        {\(token)"code":"ABCD1234","revision":\(revision),"seat":0,"started":false,"host":true,"players":[]}
        """
    }

    private static func response(_ request: URLRequest, status: Int = 200, json: String) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(json.utf8), response)
    }
}
