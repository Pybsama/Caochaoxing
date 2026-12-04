// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ChaoxingCore
@testable import IOSAppStateSupport

private final class OverhaulMockStore: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: @Sendable (URLRequest) -> (Int, [String: String], Data) = { _ in (404, [:], Data()) }
    private var recorded: [(URLRequest, Data)] = []

    func reset(_ handler: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)) {
        lock.withLock {
            self.handler = handler
            self.recorded = []
        }
    }

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    func respond(_ request: URLRequest) -> (Int, [String: String], Data) {
        let body = Self.readBody(of: request)
        let cb = lock.withLock {
            recorded.append((request, body))
            return handler
        }
        return cb(request)
    }

    var requests: [URLRequest] { lock.withLock { recorded.map(\.0) } }
    var lastBodyString: String {
        lock.withLock {
            recorded.last.flatMap { String(data: $0.1, encoding: .utf8) } ?? ""
        }
    }
}

private final class OverhaulMockURLProtocol: URLProtocol, @unchecked Sendable {
    static let store = OverhaulMockStore()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, headers, data) = Self.store.respond(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    @discardableResult func increment() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

@Suite("Overhaul contract & reliability regressions", .serialized)
struct OverhaulRegressionTests {
    private func makeConfig() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OverhaulMockURLProtocol.self]
        return config
    }

    private func makeClient() throws -> ChaoxingHTTPClient {
        let encrypted = try ChaoxingCrypto.encryptLoginField("demoPass123")
        return ChaoxingHTTPClient(
            session: ChaoxingAccountSession(
                phoneNumber: "13800138000",
                encryptedPassword: encrypted,
                name: "Demo Student",
                uid: 1000001,
                puid: 1000001,
                configuredFid: 100,
                deviceCode: "device-seed-001",
                cookies: [
                    ChaoxingStoredCookie(name: "UID", value: "1000001", domain: ".chaoxing.com"),
                    ChaoxingStoredCookie(name: "_d", value: "seed", domain: ".chaoxing.com")
                ]
            ),
            configuration: makeConfig()
        )
    }

    private func loadSharedFixture() throws -> [String: Any] {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("Tests/SharedProtocolFixtures/protocol_vectors.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let data = try Data(contentsOf: candidate)
                return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            dir.deleteLastPathComponent()
        }
        Issue.record("Could not locate Tests/SharedProtocolFixtures/protocol_vectors.json")
        return [:]
    }

    private func makeLoginWrapper(
        loginCounter: AtomicCounter? = nil,
        inner: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)
    ) -> @Sendable (URLRequest) -> (Int, [String: String], Data) {
        { req in
            let path = req.url?.path ?? ""
            if path.contains("/fanyalogin") {
                loginCounter?.increment()
                return (
                    200,
                    ["Set-Cookie": "UID=1000001; Path=/, _d=refreshed; Path=/"],
                    Data(#"{"status":true}"#.utf8)
                )
            }
            if path.contains("/apis/login/userLogin4Uname.do") {
                return (
                    200,
                    [:],
                    Data(#"{"result":1,"msg":{"uid":1000001,"puid":1000001,"name":"Demo Student","fid":100,"schoolname":"Demo Uni"}}"#.utf8)
                )
            }
            return inner(req)
        }
    }

    private func encodeRGBAAsPNG(width: Int, height: Int, rgba: [UInt8]) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var mutable = rgba
        let ctx = try #require(CGContext(
            data: &mutable,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cg = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test("Shared golden protocol fixture matches Swift implementation identically")
    func sharedGoldenProtocolFixtureMatchesSwift() async throws {
        let fixture = try loadSharedFixture()

        // 1. Enc vectors
        let encVectors = try #require(fixture["encVectors"] as? [[String: Any]])
        for vec in encVectors {
            let actual = ChaoxingCourseStudyService.buildEncSignature(
                clazzId: vec["clazzId"] as! Int,
                userId: vec["userId"] as! String,
                jobId: vec["jobId"] as! String,
                objectId: vec["objectId"] as! String,
                playingTimeMs: vec["playingTimeMs"] as! Int,
                durationMs: vec["durationMs"] as! Int,
                clipTime: vec["clipTime"] as! String
            )
            #expect(actual == (vec["expectedMd5"] as! String))
        }

        // 2. Document completion false-positive guard
        let docVectors = try #require(fixture["documentCompletionBodies"] as? [[String: Any]])
        let client = try makeClient()
        let doc = ChaoxingChapterAttachment(
            kind: .document,
            courseId: 300001,
            classId: 200001,
            chapterId: "ch-1",
            cpi: 900001,
            jobid: "job-doc-1",
            objectId: "obj-doc-1",
            jtoken: "jt-1",
            name: "Lecture.pdf",
            isPassed: false
        )
        for vec in docVectors {
            let body = vec["body"] as! String
            let expected = vec["expectCompleted"] as! Bool
            OverhaulMockURLProtocol.store.reset { _ in (200, [:], Data(body.utf8)) }
            let actual = try await ChaoxingCourseStudyService.completeDocumentTask(client: client, task: doc)
            #expect(actual == expected, "Mismatch for \(vec["label"] ?? "")")
        }

        // 3. Property-nested begins/ends + non-scientific rt formatting
        let clipHtml = try #require(fixture["propertyClipHtml"] as? String)
        let expectedClip = try #require(fixture["expectedPropertyClip"] as? [String: Any])
        let videos = try ChaoxingCourseStudyService.parseChapterCardsHTML(
            clipHtml,
            courseId: 300001,
            classId: 200001,
            chapterId: "800101"
        )
        let video = try #require(videos.first)
        #expect(video.jobid == (expectedClip["jobid"] as! String))
        #expect(video.begins == (expectedClip["begins"] as! Int))
        #expect(video.ends == (expectedClip["ends"] as! Int))
        #expect(abs(video.rt - (expectedClip["rt"] as! Double)) < 1e-9)

        OverhaulMockURLProtocol.store.reset { _ in (200, [:], Data(#"{"isPassed":false}"#.utf8)) }
        let patchedVideo = ChaoxingVideoTask(
            courseId: video.courseId,
            classId: video.classId,
            chapterId: video.chapterId,
            cpi: video.cpi,
            userid: video.userid,
            jobid: video.jobid,
            objectId: video.objectId,
            name: video.name,
            otherInfo: video.otherInfo,
            dtoken: "dtoken-test",
            duration: 200,
            attDuration: 200,
            attDurationEnc: video.attDurationEnc,
            rt: video.rt,
            begins: video.begins,
            ends: video.ends,
            reportUrl: video.reportUrl
        )
        _ = try await ChaoxingCourseStudyService.sendVideoLog(client: client, task: patchedVideo, playingTimeSec: 60, event: .playing)
        let lastURL = try #require(OverhaulMockURLProtocol.store.requests.last?.url?.absoluteString)
        #expect(lastURL.contains("rt=0.00001"))
        #expect(!lastURL.contains("e-") && !lastURL.contains("E-"))

        // 4. Diagnostics sanitization
        let diag = try #require(fixture["diagnosticsRedaction"] as? [String: Any])
        let sanitized = ChaoxingDiagnostics.sanitize(diag["rawInput"] as! String)
        for secret in (diag["forbiddenSubstrings"] as! [String]) {
            #expect(!sanitized.contains(secret), "Leaked secret \(secret) in \(sanitized)")
        }

        // 5. Auth password policy (6-char and 24+ char accepted; empty and >128 rejected)
        let pwdPolicy = try #require(fixture["passwordPolicy"] as? [String: Any])
        OverhaulMockURLProtocol.store.reset(makeLoginWrapper { _ in (404, [:], Data()) })
        for accepted in (pwdPolicy["accepted"] as! [String]) {
            let session = try await ChaoxingAuthService.login(
                phoneNumber: "13800138000",
                password: accepted,
                configuration: makeConfig()
            )
            #expect(session.uid == 1000001)
        }
        for rejected in (pwdPolicy["rejected"] as! [String]) {
            await #expect(throws: ChaoxingError.self) {
                try await ChaoxingAuthService.login(
                    phoneNumber: "13800138000",
                    password: rejected,
                    configuration: makeConfig()
                )
            }
        }
        let maxLen = pwdPolicy["maxLength"] as! Int
        await #expect(throws: ChaoxingError.self) {
            try await ChaoxingAuthService.login(
                phoneNumber: "13800138000",
                password: String(repeating: "x", count: maxLen + 1),
                configuration: makeConfig()
            )
        }

        // 6. Location formatting %.6f consistency
        let locVec = try #require(fixture["locationFormatting"] as? [String: Any])
        OverhaulMockURLProtocol.store.reset { _ in (200, [:], Data("success".utf8)) }
        let activity = ChaoxingSignActivity(
            id: 5001, startTimeMs: nil, endTimeMs: nil, userStatus: 0, otherId: "4",
            isLook: true, type: 2, activeType: 2, nameOne: "LocTest", status: 1,
            nameFour: "", courseId: 11, classId: 22, courseName: "Course", extContent: ""
        )
        let loc = ChaoxingLocationSignInfo(
            latitude: locVec["latitude"] as! Double,
            longitude: locVec["longitude"] as! Double,
            address: "Gate 1",
            enableRandomOffset: false
        )
        let outcome = try await ChaoxingSignExecutor.signLocation(
            client: client,
            activity: activity,
            location: loc
        )
        #expect(outcome.success)
        let reqBody = (OverhaulMockURLProtocol.store.lastBodyString.removingPercentEncoding ?? OverhaulMockURLProtocol.store.lastBodyString)
        let reqURL = OverhaulMockURLProtocol.store.requests.last?.url?.absoluteString.removingPercentEncoding ?? ""
        let payload = reqURL + "&" + reqBody
        #expect(payload.contains("latitude=\(locVec["expectedLat"] as! String)"))
        #expect(payload.contains("longitude=\(locVec["expectedLon"] as! String)"))
    }

    @Test("sendVideoLog does not relogin on valid JSON without isPassed, and preSign throws on double 302")
    func sendVideoLogAndPreSign302Guard() async throws {
        let loginCalls = AtomicCounter()
        let logCalls = AtomicCounter()
        OverhaulMockURLProtocol.store.reset(makeLoginWrapper(loginCounter: loginCalls) { req in
            let path = req.url?.path ?? ""
            if path.contains("/multimedia/log/") {
                let n = logCalls.increment()
                if n == 1 {
                    return (200, [:], Data(#"{"result":false,"msg":"rate limited"}"#.utf8))
                } else if n == 2 {
                    return (302, ["Location": "https://passport2.chaoxing.com/login"], Data())
                } else {
                    return (200, [:], Data(#"{"isPassed":true}"#.utf8))
                }
            }
            if path.contains("/newsign/preSign") {
                return (302, ["Location": "https://passport2.chaoxing.com/login"], Data())
            }
            return (404, [:], Data())
        })

        let client = try makeClient()
        let task = ChaoxingVideoTask(
            courseId: 1,
            classId: 2,
            chapterId: "ch1",
            cpi: 3,
            userid: "1000001",
            jobid: "j1",
            objectId: "0123456789abcdef0123456789abcdef",
            name: "v.mp4",
            otherInfo: "info",
            dtoken: "dt1",
            duration: 100,
            attDuration: 100,
            attDurationEnc: "enc",
            reportUrl: "https://mooc1-2.chaoxing.com/multimedia/log/a/3"
        )

        let first = try await ChaoxingCourseStudyService.sendVideoLog(client: client, task: task, playingTimeSec: 30, event: .playing)
        #expect(!first.isPassed)
        #expect(loginCalls.count == 0)

        let second = try await ChaoxingCourseStudyService.sendVideoLog(client: client, task: task, playingTimeSec: 60, event: .playing)
        #expect(second.isPassed)
        #expect(loginCalls.count == 1)

        // preSign double-302 must throw sessionExpired instead of parsing empty 302 body
        let activity = ChaoxingSignActivity(
            id: 5002, startTimeMs: nil, endTimeMs: nil, userStatus: 0, otherId: "0",
            isLook: true, type: 2, activeType: 2, nameOne: "PreSign302", status: 1,
            nameFour: "", courseId: 11, classId: 22, courseName: "Course", extContent: ""
        )
        await #expect(throws: ChaoxingError.self) {
            try await ChaoxingSignExecutor.preSign(client: client, activity: activity)
        }
        #expect(loginCalls.count == 2)
    }

    @Test("Uncovered services auto-relogin and cachedCourseIdByClassId skips course list fetch")
    func autoReloginAndCachedCourseIdBypass() async throws {
        let loginCalls = AtomicCounter()
        let courseListCalls = AtomicCounter()
        let actCalls = AtomicCounter()
        let cloudCalls = AtomicCounter()
        let faceProfileCalls = AtomicCounter()
        let faceCheckCalls = AtomicCounter()
        let signCodeCalls = AtomicCounter()

        OverhaulMockURLProtocol.store.reset(makeLoginWrapper(loginCounter: loginCalls) { req in
            let path = req.url?.path ?? ""
            if path.contains("/v2/apis/active/student/activelist") {
                return actCalls.increment() == 1 ? (401, [:], Data()) : (200, [:], Data(#"{"data":{"activeList":[]}}"#.utf8))
            }
            if path.contains("/api/token/uservalid") {
                return cloudCalls.increment() == 1 ? (401, [:], Data()) : (200, [:], Data(#"{"_token":"tok-refreshed"}"#.utf8))
            }
            if path.contains("/v2/apis/sign/collectionfilephotoEnc") {
                return faceProfileCalls.increment() == 1 ? (401, [:], Data()) : (200, [:], Data(#"{"data":{"oldObjectId":"face-obj-123"}}"#.utf8))
            }
            if path.contains("/pptSign/check-face-result") {
                return faceCheckCalls.increment() == 1
                    ? (401, [:], Data())
                    : (200, [:], Data(#"{"status":true,"msg":"ok","enc":"face-enc-xyz"}"#.utf8))
            }
            if path.contains("/widget/sign/pcStuSignController/checkSignCode") {
                return signCodeCalls.increment() == 1 ? (401, [:], Data()) : (200, [:], Data(#"{"result":1,"msg":"ok"}"#.utf8))
            }
            if path.contains("/v2/apis/active/getPPTActiveInfo") {
                return (200, [:], Data(#"{"data":{"name":"QR Sign","otherId":2,"courseId":0,"classId":222,"ifrefreshewm":1}}"#.utf8))
            }
            if path.contains("/mycourse/backclazzdata") {
                courseListCalls.increment()
                return (200, [:], Data(#"{"channelList":[]}"#.utf8))
            }
            return (404, [:], Data())
        })

        let client = try makeClient()
        let course = ChaoxingCourse(courseName: "Math", teacherName: "Prof", courseId: 111, classId: 222, imageURL: "")

        #expect(try await ChaoxingActivityService.fetchCourseActivities(client: client, course: course).isEmpty)
        #expect(try await ChaoxingCloudDriveService.getCloudToken(client: client) == "tok-refreshed")
        #expect(try await ChaoxingFaceService.fetchUserProfileFaceObjectId(client: client) == "face-obj-123")
        #expect(try await ChaoxingFaceService.checkFaceResultAndGetEnc(client: client, objectId: "face-obj-123", activeId: 9001) == "face-enc-xyz")
        #expect(try await ChaoxingSignExecutor.checkSignCode(client: client, activeId: 9001, signCode: "1234"))
        #expect(loginCalls.count == 5)

        let detail = try await ChaoxingActivityService.fetchSignDetail(
            client: client,
            activeId: 9001,
            fallbackClassId: 222,
            fallbackCourseId: 0,
            cachedCourseIdByClassId: [222: 999888]
        )
        #expect(detail.signOutInfo.courseId == 999888)
        #expect(courseListCalls.count == 0)
    }

    @Test("fetchChapterContent skips /ananas/status for already-passed videos when skipPassedMediaMetadata is true")
    func skipPassedMediaMetadataInScan() async throws {
        let statusCalls = AtomicCounter()
        OverhaulMockURLProtocol.store.reset { req in
            let path = req.url?.path ?? ""
            if path.contains("/knowledge/cards") {
                let html = """
                <script>
                mArg = {"defaults":{"fid":"100","userid":"1000001","reportTimeInterval":60,"cpi":900001,"reportUrl":"https://mooc1-2.chaoxing.com/multimedia/log/a/900001"},"attachments":[
                  {"jobid":"job-passed","type":"video","isPassed":true,"otherInfo":"nodeId_1","property":{"name":"Done.mp4","objectid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
                  {"jobid":"job-pending","type":"video","isPassed":false,"otherInfo":"nodeId_1","property":{"name":"Todo.mp4","objectid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
                ]};
                </script>
                """
                return (200, [:], Data(html.utf8))
            }
            if path.contains("/ananas/status/") {
                statusCalls.increment()
                return (200, [:], Data(#"{"duration":120,"dtoken":"dt-pending","http":"https://cdn.example/v.mp4"}"#.utf8))
            }
            return (404, [:], Data())
        }
        let client = try makeClient()
        let content = try await ChaoxingCourseStudyService.fetchChapterContent(
            client: client,
            courseId: 300001,
            classId: 200001,
            chapterId: "800101",
            cpi: 900001,
            skipPassedMediaMetadata: true
        )
        #expect(content.videos.count == 2)
        #expect(statusCalls.count == 1)
        #expect(content.videos.first(where: { $0.jobid == "job-pending" })?.dtoken == "dt-pending")
    }

    @Test("Branch-and-bound captcha solver handles tightly-cropped 1px border cutout fast and accurately")
    func captchaSolverTightBorderAndSpeed() throws {
        let bgW = 320, bgH = 160, cutW = 60, cutH = 60
        let targetX = 187, targetY = 48

        var bgRGBA = [UInt8](repeating: 255, count: bgW * bgH * 4)
        for y in 0..<bgH {
            for x in 0..<bgW {
                let v = UInt8(60 + ((x * 7 + y * 11) % 30))
                let idx = (y * bgW + x) * 4
                bgRGBA[idx] = v; bgRGBA[idx + 1] = v; bgRGBA[idx + 2] = v; bgRGBA[idx + 3] = 255
            }
        }
        var cutRGBA = [UInt8](repeating: 0, count: cutW * cutH * 4)
        for dy in 0..<cutH {
            for dx in 0..<cutW {
                let inCorner = (dx < 8 && dy < 8) || (dx >= cutW - 8 && dy >= cutH - 8)
                if !inCorner {
                    let cIdx = (dy * cutW + dx) * 4
                    cutRGBA[cIdx] = 255; cutRGBA[cIdx + 1] = 255; cutRGBA[cIdx + 2] = 255; cutRGBA[cIdx + 3] = 255
                    let bIdx = ((targetY + dy) * bgW + (targetX + dx)) * 4
                    bgRGBA[bIdx] = 240; bgRGBA[bIdx + 1] = 240; bgRGBA[bIdx + 2] = 240; bgRGBA[bIdx + 3] = 255
                }
            }
        }

        let shadeData = try encodeRGBAAsPNG(width: bgW, height: bgH, rgba: bgRGBA)
        let cutData = try encodeRGBAAsPNG(width: cutW, height: cutH, rgba: cutRGBA)

        let t0 = ContinuousClock.now
        let solved = ChaoxingCaptchaSolver.estimateXPosition(shadeImageData: shadeData, cutoutImageData: cutData)
        let elapsed = t0.duration(to: .now)
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        let x = try #require(solved)
        #expect(abs(x - targetX) <= 2, "Expected \(targetX)±2, got \(x)")
        #expect(elapsedMs < 250.0, "Expected fast branch-and-bound solve, got \(elapsedMs)ms")
    }
}
