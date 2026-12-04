// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.core.service

import com.caochaoxing.core.crypto.ChaoxingCaptchaSolver
import com.caochaoxing.core.crypto.ChaoxingCrypto
import com.caochaoxing.core.crypto.PixelImage
import com.caochaoxing.core.model.ChaoxingAccountSession
import com.caochaoxing.core.model.ChaoxingAttachmentKind
import com.caochaoxing.core.model.ChaoxingChapterAttachment
import com.caochaoxing.core.model.ChaoxingChapterContent
import com.caochaoxing.core.model.ChaoxingChapterNode
import com.caochaoxing.core.model.ChaoxingCourse
import com.caochaoxing.core.model.ChaoxingCourseChaptersResult
import com.caochaoxing.core.model.ChaoxingError
import com.caochaoxing.core.model.ChaoxingLocationSignInfo
import com.caochaoxing.core.model.ChaoxingSignActivity
import com.caochaoxing.core.model.ChaoxingStoredCookie
import com.caochaoxing.core.model.ChaoxingVideoDragEvent
import com.caochaoxing.core.model.ChaoxingVideoLogResponse
import com.caochaoxing.core.model.ChaoxingVideoTask
import com.caochaoxing.core.network.ChaoxingHttpClient
import com.caochaoxing.core.signer.ChaoxingSignExecutor
import com.caochaoxing.core.study.ChaoxingStudyDependencies
import com.caochaoxing.core.study.ChaoxingStudyEngine
import com.caochaoxing.core.util.ChaoxingDiagnostics
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.random.Random

class OverhaulRegressionAndContractTest {

    private fun loadSharedProtocolFixture(): kotlinx.serialization.json.JsonObject {
        var dir: File? = File(System.getProperty("user.dir")).canonicalFile
        while (dir != null) {
            val candidate = File(dir, "Tests/SharedProtocolFixtures/protocol_vectors.json")
            if (candidate.isFile) {
                return Json.parseToJsonElement(candidate.readText(Charsets.UTF_8)).jsonObject
            }
            dir = dir.parentFile
        }
        error("Could not locate Tests/SharedProtocolFixtures/protocol_vectors.json from ${System.getProperty("user.dir")}")
    }

    private fun testSession(phone: String = "13800138000"): ChaoxingAccountSession =
        ChaoxingAccountSession(
            phoneNumber = phone,
            encryptedPassword = ChaoxingCrypto.encryptLoginField("demoPass123"),
            name = "Demo Student",
            uid = 1000001,
            puid = 1000001,
            configuredFid = 100,
            deviceCode = "device-seed-001",
            cookies = listOf(
                ChaoxingStoredCookie(name = "UID", value = "1000001", domain = ".chaoxing.com"),
                ChaoxingStoredCookie(name = "_d", value = "seed", domain = ".chaoxing.com"),
            ),
        )

    private fun loginDispatcher(
        onLogin: (() -> Unit)? = null,
        handler: (RecordedRequest) -> MockResponse,
    ): Dispatcher = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
            val path = request.path.orEmpty()
            if (path.startsWith("/fanyalogin")) {
                onLogin?.invoke()
                return MockResponse()
                    .setResponseCode(200)
                    .addHeader("Set-Cookie", "UID=1000001; Path=/")
                    .addHeader("Set-Cookie", "_d=refreshed; Path=/")
                    .setBody("""{"status":true}""")
            }
            if (path.startsWith("/apis/login/userLogin4Uname.do")) {
                return MockResponse()
                    .setResponseCode(200)
                    .setBody("""{"result":1,"msg":{"uid":1000001,"puid":1000001,"name":"Demo Student","fid":100,"schoolname":"Demo Uni"}}""")
            }
            return handler(request)
        }
    }

    @Test
    fun sharedGoldenProtocolFixtureMatchesKotlinImplementation() = runTest {
        val fixture = loadSharedProtocolFixture()

        // 1. Enc vectors
        for (item in fixture["encVectors"]!!.jsonArray) {
            val obj = item.jsonObject
            val actual = ChaoxingCourseStudyService.buildEncSignature(
                clazzId = obj["clazzId"]!!.jsonPrimitive.int,
                userId = obj["userId"]!!.jsonPrimitive.content,
                jobId = obj["jobId"]!!.jsonPrimitive.content,
                objectId = obj["objectId"]!!.jsonPrimitive.content,
                playingTimeMs = obj["playingTimeMs"]!!.jsonPrimitive.int,
                durationMs = obj["durationMs"]!!.jsonPrimitive.int,
                clipTime = obj["clipTime"]!!.jsonPrimitive.content,
            )
            assertEquals(obj["expectedMd5"]!!.jsonPrimitive.content, actual)
        }

        // 2. Document completion false-positive guard
        val docServer = MockWebServer()
        docServer.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(docServer.url("/").toString())
            val client = ChaoxingHttpClient(session = testSession())
            val doc = ChaoxingChapterAttachment(
                kind = ChaoxingAttachmentKind.DOCUMENT,
                courseId = 300001L,
                classId = 200001,
                chapterId = "ch-1",
                jobid = "job-doc-1",
                objectId = "obj-doc-1",
                jtoken = "jt-1",
                name = "Lecture.pdf",
                isPassed = false,
            )
            for (vec in fixture["documentCompletionBodies"]!!.jsonArray) {
                val obj = vec.jsonObject
                val label = obj["label"]!!.jsonPrimitive.content
                val body = obj["body"]!!.jsonPrimitive.content
                val expected = obj["expectCompleted"]!!.jsonPrimitive.boolean
                docServer.enqueue(MockResponse().setResponseCode(200).setBody(body))
                val actual = ChaoxingCourseStudyService.completeDocumentTask(endpoints, client, doc)
                assertEquals(expected, actual, "Document completion mismatch for: $label")
            }
        } finally {
            docServer.shutdown()
        }

        // 3. Property-nested begins/ends + tiny rt formatting (no scientific notation)
        val clipHtml = fixture["propertyClipHtml"]!!.jsonPrimitive.content
        val expectedClip = fixture["expectedPropertyClip"]!!.jsonObject
        val videos = ChaoxingCourseStudyService.parseChapterCardsHtml(
            html = clipHtml,
            courseId = 300001L,
            classId = 200001,
            chapterId = "800101",
        )
        assertEquals(1, videos.size)
        val video = videos.first()
        assertEquals(expectedClip["jobid"]!!.jsonPrimitive.content, video.jobid)
        assertEquals(expectedClip["begins"]!!.jsonPrimitive.int, video.begins)
        assertEquals(expectedClip["ends"]!!.jsonPrimitive.int, video.ends)
        assertEquals(expectedClip["rt"]!!.jsonPrimitive.double, video.rt, 1e-9)

        val rtServer = MockWebServer()
        rtServer.start()
        try {
            val base = rtServer.url("/").toString().trimEnd('/')
            val endpoints = ChaoxingEndpoints.forTesting(base)
            val client = ChaoxingHttpClient(session = testSession())
            rtServer.enqueue(MockResponse().setResponseCode(200).setBody("""{"isPassed":false}"""))
            val patchedVideo = video.copy(
                dtoken = "dtoken-test",
                duration = 200,
                reportUrl = "$base/multimedia/log/a/900001",
            )
            ChaoxingCourseStudyService.sendVideoLog(endpoints, client, patchedVideo, 60, ChaoxingVideoDragEvent.PLAYING)
            val recorded = rtServer.takeRequest(2, TimeUnit.SECONDS)!!
            val query = recorded.path.orEmpty()
            assertTrue(query.contains("rt=0.00001"), "Expected non-scientific rt=0.00001 in $query")
            assertFalse(query.contains("E-") || query.contains("e-"), "Scientific notation leaked in $query")
        } finally {
            rtServer.shutdown()
        }

        // 4. Diagnostics redaction vector
        val diagObj = fixture["diagnosticsRedaction"]!!.jsonObject
        val sanitized = ChaoxingDiagnostics.sanitize(diagObj["rawInput"]!!.jsonPrimitive.content)
        for (secret in diagObj["forbiddenSubstrings"]!!.jsonArray) {
            val s = secret.jsonPrimitive.content
            assertFalse(sanitized.contains(s), "Sanitized output leaked secret '$s': $sanitized")
        }

        // 5. Auth password policy (6-char and 24+ char accepted; empty and >128 rejected)
        val pwdPolicy = fixture["passwordPolicy"]!!.jsonObject
        val authServer = MockWebServer()
        authServer.dispatcher = loginDispatcher { MockResponse().setResponseCode(404) }
        authServer.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(authServer.url("/").toString())
            for (pwd in pwdPolicy["accepted"]!!.jsonArray) {
                val session = ChaoxingAuthService.login(
                    endpoints = endpoints,
                    phoneNumber = "13800138000",
                    password = pwd.jsonPrimitive.content,
                )
                assertEquals(1000001, session.uid)
            }
            for (pwd in pwdPolicy["rejected"]!!.jsonArray) {
                val ex = runCatching {
                    ChaoxingAuthService.login(
                        endpoints = endpoints,
                        phoneNumber = "13800138000",
                        password = pwd.jsonPrimitive.content,
                    )
                }.exceptionOrNull()
                assertTrue(ex is ChaoxingError.InvalidInput, "Expected InvalidInput for rejected password")
            }
            val overMax = "x".repeat(pwdPolicy["maxLength"]!!.jsonPrimitive.int + 1)
            val exOver = runCatching {
                ChaoxingAuthService.login(
                    endpoints = endpoints,
                    phoneNumber = "13800138000",
                    password = overMax,
                )
            }.exceptionOrNull()
            assertTrue(exOver is ChaoxingError.InvalidInput, "Expected InvalidInput for >maxLength password")
        } finally {
            authServer.shutdown()
        }

        // 6. Location formatting %.6f consistency
        val locVec = fixture["locationFormatting"]!!.jsonObject
        val locServer = MockWebServer()
        locServer.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(locServer.url("/").toString())
            val client = ChaoxingHttpClient(session = testSession())
            locServer.enqueue(MockResponse().setResponseCode(200).setBody("success"))
            val activity = ChaoxingSignActivity(
                id = 5001L,
                startTimeMs = null,
                endTimeMs = null,
                userStatus = 0,
                otherId = "4",
                isLook = true,
                type = 2,
                activeType = 2,
                nameOne = "LocTest",
                status = 1,
                nameFour = "",
                courseId = 11L,
                classId = 22,
                courseName = "Course",
                extContent = "",
            )
            val loc = ChaoxingLocationSignInfo(
                latitude = locVec["latitude"]!!.jsonPrimitive.double,
                longitude = locVec["longitude"]!!.jsonPrimitive.double,
                address = "Gate 1",
                enableRandomOffset = false,
            )
            val outcome = ChaoxingSignExecutor.signLocation(
                endpoints = endpoints,
                client = client,
                activity = activity,
                location = loc,
            )
            assertTrue(outcome.success)
            val recorded = locServer.takeRequest(2, TimeUnit.SECONDS)!!
            val payload = URLDecoder.decode(
                recorded.path.orEmpty() + "&" + recorded.body.readUtf8(),
                StandardCharsets.UTF_8,
            )
            val expLat = locVec["expectedLat"]!!.jsonPrimitive.content
            val expLon = locVec["expectedLon"]!!.jsonPrimitive.content
            assertTrue(payload.contains("latitude=$expLat"), "Outer latitude must use %.6f ($expLat): $payload")
            assertTrue(payload.contains("longitude=$expLon"), "Outer longitude must use %.6f ($expLon): $payload")
        } finally {
            locServer.shutdown()
        }
    }

    @Test
    fun sendVideoLogDoesNotReloginOnValidJsonMissingIsPassedAndReloginsOn302() = runTest {
        val loginCalls = AtomicInteger(0)
        val logCalls = AtomicInteger(0)
        val server = MockWebServer()
        server.dispatcher = loginDispatcher(onLogin = { loginCalls.incrementAndGet() }) { req ->
            if (req.path.orEmpty().startsWith("/multimedia/log/")) {
                when (logCalls.incrementAndGet()) {
                    1 -> MockResponse().setResponseCode(200).setBody("""{"result":false,"msg":"rate limited"}""")
                    2 -> MockResponse().setResponseCode(302).addHeader("Location", "https://passport2.chaoxing.com/login")
                    else -> MockResponse().setResponseCode(200).setBody("""{"isPassed":true}""")
                }
            } else {
                MockResponse().setResponseCode(404)
            }
        }
        server.start()
        try {
            val base = server.url("/").toString().trimEnd('/')
            val endpoints = ChaoxingEndpoints.forTesting(base)
            val client = ChaoxingHttpClient(session = testSession())
            val task = ChaoxingVideoTask(
                courseId = 1L,
                classId = 2,
                chapterId = "ch1",
                cpi = 3L,
                userid = "1000001",
                jobid = "j1",
                objectId = "0123456789abcdef0123456789abcdef",
                name = "v.mp4",
                otherInfo = "info",
                dtoken = "dt1",
                duration = 100,
                attDuration = 100,
                attDurationEnc = "enc",
                reportUrl = "$base/multimedia/log/a/3",
            )

            val first = ChaoxingCourseStudyService.sendVideoLog(endpoints, client, task, 30, ChaoxingVideoDragEvent.PLAYING)
            assertFalse(first.isPassed)
            assertEquals(0, loginCalls.get(), "Valid JSON without isPassed must not trigger reLogin")

            val second = ChaoxingCourseStudyService.sendVideoLog(endpoints, client, task, 60, ChaoxingVideoDragEvent.PLAYING)
            assertTrue(second.isPassed)
            assertEquals(1, loginCalls.get(), "302 to login must trigger single reLogin")
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun uncoveredServicesAutoReloginAndCachedCourseIdSkipsCourseListFetch() = runTest {
        val loginCalls = AtomicInteger(0)
        val courseListCalls = AtomicInteger(0)
        val actCalls = AtomicInteger(0)
        val cloudCalls = AtomicInteger(0)
        val faceProfileCalls = AtomicInteger(0)
        val faceCheckCalls = AtomicInteger(0)
        val signCodeCalls = AtomicInteger(0)

        val server = MockWebServer()
        server.dispatcher = loginDispatcher(onLogin = { loginCalls.incrementAndGet() }) { req ->
            val path = req.path.orEmpty()
            when {
                path.startsWith("/v2/apis/active/student/activelist") -> {
                    if (actCalls.incrementAndGet() == 1) MockResponse().setResponseCode(401)
                    else MockResponse().setResponseCode(200).setBody("""{"data":{"activeList":[]}}""")
                }
                path.startsWith("/api/token/uservalid") -> {
                    if (cloudCalls.incrementAndGet() == 1) MockResponse().setResponseCode(401)
                    else MockResponse().setResponseCode(200).setBody("""{"_token":"tok-refreshed"}""")
                }
                path.startsWith("/v2/apis/sign/collectionfilephotoEnc") -> {
                    if (faceProfileCalls.incrementAndGet() == 1) MockResponse().setResponseCode(401)
                    else MockResponse().setResponseCode(200).setBody("""{"data":{"oldObjectId":"face-obj-123"}}""")
                }
                path.startsWith("/pptSign/check-face-result") -> {
                    if (faceCheckCalls.incrementAndGet() == 1) MockResponse().setResponseCode(401)
                    else MockResponse().setResponseCode(200).setBody("""{"status":true,"msg":"ok","enc":"face-enc-xyz"}""")
                }
                path.startsWith("/widget/sign/pcStuSignController/checkSignCode") -> {
                    if (signCodeCalls.incrementAndGet() == 1) MockResponse().setResponseCode(401)
                    else MockResponse().setResponseCode(200).setBody("""{"result":1,"msg":"ok"}""")
                }
                path.startsWith("/v2/apis/active/getPPTActiveInfo") -> {
                    MockResponse().setResponseCode(200).setBody(
                        """{"data":{"name":"QR Sign","otherId":2,"courseId":0,"classId":222,"ifrefreshewm":1}}""",
                    )
                }
                path.startsWith("/mycourse/backclazzdata") -> {
                    courseListCalls.incrementAndGet()
                    MockResponse().setResponseCode(200).setBody("""{"channelList":[]}""")
                }
                else -> MockResponse().setResponseCode(404)
            }
        }
        server.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(server.url("/").toString())
            val client = ChaoxingHttpClient(session = testSession())
            val course = ChaoxingCourse("Math", "Prof", 111L, 222, "")

            assertTrue(ChaoxingActivityService.fetchCourseActivities(endpoints, client, course).isEmpty())
            assertEquals("tok-refreshed", ChaoxingCloudDriveService.getCloudToken(endpoints, client))
            assertEquals("face-obj-123", ChaoxingFaceService.fetchUserProfileFaceObjectId(endpoints, client))
            assertEquals(
                "face-enc-xyz",
                ChaoxingFaceService.checkFaceResultAndGetEnc(endpoints, client, objectId = "face-obj-123", activeId = 9001L),
            )
            assertTrue(ChaoxingSignExecutor.checkSignCode(endpoints, client, 9001L, "1234"))
            assertEquals(5, loginCalls.get(), "Each 401 should recover via auto-reLogin")

            val detail = ChaoxingActivityService.fetchSignDetail(
                endpoints = endpoints,
                client = client,
                activeId = 9001L,
                fallbackClassId = 222,
                fallbackCourseId = 0L,
                cachedCourseIdByClassId = mapOf(222 to 999888L),
            )
            assertEquals(999888L, detail.signOutInfo.courseId)
            assertEquals(0, courseListCalls.get(), "cachedCourseIdByClassId must avoid /mycourse/backclazzdata round-trip")
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun concurrentSiblingRequestsSurviveReloginWithoutSessionExpiredError() = runTest {
        val loginCalls = AtomicInteger(0)
        val firstBatchGate = CountDownLatch(2)
        val courseCalls = AtomicInteger(0)

        val server = MockWebServer()
        server.dispatcher = loginDispatcher(onLogin = { loginCalls.incrementAndGet() }) { req ->
            val path = req.path.orEmpty()
            if (path.startsWith("/mycourse/backclazzdata")) {
                val n = courseCalls.incrementAndGet()
                if (n <= 2) {
                    firstBatchGate.countDown()
                    firstBatchGate.await(2, TimeUnit.SECONDS)
                    if (n == 1) {
                        MockResponse().setResponseCode(401)
                    } else {
                        Thread.sleep(60)
                        MockResponse().setResponseCode(200).setBody("""{"channelList":[]}""")
                    }
                } else {
                    MockResponse().setResponseCode(200).setBody("""{"channelList":[]}""")
                }
            } else {
                MockResponse().setResponseCode(404)
            }
        }
        server.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(server.url("/").toString())
            val client = ChaoxingHttpClient(session = testSession())
            val results = coroutineScope {
                listOf(
                    async { ChaoxingCourseService.fetchCourses(endpoints, client) },
                    async { ChaoxingCourseService.fetchCourses(endpoints, client) },
                ).awaitAll()
            }
            assertEquals(2, results.size)
            assertEquals(1, loginCalls.get(), "Coalesced reLogin should run exactly once")
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun fetchChapterContentSkipsPassedMediaMetadataDuringBatchScan() = runTest {
        val statusCalls = AtomicInteger(0)
        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path.contains("/knowledge/cards") -> MockResponse().setResponseCode(200).setBody(
                        """
                        <script>
                        mArg = {"defaults":{"fid":"100","userid":"1000001","reportTimeInterval":60,"cpi":900001,"reportUrl":"https://mooc1-2.chaoxing.com/multimedia/log/a/900001"},"attachments":[
                          {"jobid":"job-passed","type":"video","isPassed":true,"otherInfo":"nodeId_1","property":{"name":"Done.mp4","objectid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
                          {"jobid":"job-pending","type":"video","isPassed":false,"otherInfo":"nodeId_1","property":{"name":"Todo.mp4","objectid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
                        ]};
                        </script>
                        """.trimIndent(),
                    )
                    path.startsWith("/ananas/status/") -> {
                        statusCalls.incrementAndGet()
                        MockResponse().setResponseCode(200).setBody("""{"duration":120,"dtoken":"dt-pending","http":"https://cdn.example/v.mp4"}""")
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        try {
            val endpoints = ChaoxingEndpoints.forTesting(server.url("/").toString())
            val client = ChaoxingHttpClient(session = testSession())
            val content = ChaoxingCourseStudyService.fetchChapterContent(
                endpoints = endpoints,
                client = client,
                courseId = 300001L,
                classId = 200001,
                chapterId = "800101",
                cpi = 900001L,
                skipPassedMediaMetadata = true,
            )
            assertEquals(2, content.videos.size)
            assertEquals(1, statusCalls.get(), "Must skip /ananas/status for already-passed video during scan")
            assertEquals("dt-pending", content.videos.first { it.jobid == "job-pending" }.dtoken)
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun captchaSolverHandlesTightlyCroppedBorderAndRunsFast() {
        val bgW = 320
        val bgH = 160
        val cutW = 60
        val cutH = 60
        val targetX = 187
        val targetY = 48

        val rng = Random(42)
        val bg = IntArray(bgW * bgH) { i ->
            val x = i % bgW
            val y = i / bgW
            val v = (60 + ((x * 7 + y * 11) % 30) + rng.nextInt(-5, 6)).coerceIn(0, 255)
            (0xFF shl 24) or (v shl 16) or (v shl 8) or v
        }

        val cut = IntArray(cutW * cutH)
        for (dy in 0 until cutH) {
            for (dx in 0 until cutW) {
                val inCorner = (dx < 8 && dy < 8) || (dx >= cutW - 8 && dy >= cutH - 8)
                if (!inCorner) {
                    cut[dy * cutW + dx] = 0xFFFFFFFF.toInt()
                    bg[(targetY + dy) * bgW + (targetX + dx)] = 0xFFF0F0F0.toInt()
                }
            }
        }

        val shadeImg = PixelImage(bgW, bgH, bg)
        val cutImg = PixelImage(cutW, cutH, cut)
        repeat(2) { ChaoxingCaptchaSolver.estimateXPosition(shadeImg, cutImg) }

        val t0 = System.nanoTime()
        val solved = ChaoxingCaptchaSolver.estimateXPosition(shadeImg, cutImg)
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0

        assertNotNull(solved)
        assertTrue(solved!! in (targetX - 2)..(targetX + 2), "Expected $targetX±2, got $solved")
        assertTrue(elapsedMs < 100.0, "Branch-and-bound solver took ${elapsedMs}ms (expected <100ms)")
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun studyEngineCompletesFourStagePrerequisiteUnlockCourse() = runTest {
        val course = ChaoxingCourse("Unlock Course", "Prof", 7001L, 8001, "", cpi = 9001L)
        val unlockedStage = AtomicInteger(1)
        val completedChapters = mutableSetOf<String>()
        val scanPasses = AtomicInteger(0)

        val deps = object : ChaoxingStudyDependencies {
            override suspend fun fetchCourseChapters(
                client: ChaoxingHttpClient,
                courseId: Long,
                classId: Int,
                knownCpi: Long,
            ): ChaoxingCourseChaptersResult {
                scanPasses.incrementAndGet()
                // List stages in reverse order (4..1) so Pass 1 scans 4,3,2 as locked and completes 1
                // (unlocking 2 for Pass 2), forcing 4 real prerequisite-unlock passes (> old 2-pass limit).
                val chapters = (4 downTo 1).map { idx ->
                    ChaoxingChapterNode(
                        id = "ch-$idx",
                        title = "Stage $idx",
                        sectionTitle = "S",
                        courseId = courseId,
                        classId = classId,
                        pendingJobCount = if ("ch-$idx" in completedChapters) 0 else 1,
                    )
                }
                return ChaoxingCourseChaptersResult(cpi = 9001L, chapters = chapters)
            }

            override suspend fun fetchChapterContent(
                client: ChaoxingHttpClient,
                courseId: Long,
                classId: Int,
                chapterId: String,
                cpi: Long,
            ): ChaoxingChapterContent {
                val idx = chapterId.removePrefix("ch-").toInt()
                if (idx > unlockedStage.get()) {
                    return ChaoxingChapterContent(videos = emptyList())
                }
                val done = chapterId in completedChapters
                return ChaoxingChapterContent(
                    videos = emptyList(),
                    otherAttachments = listOf(
                        ChaoxingChapterAttachment(
                            kind = ChaoxingAttachmentKind.DOCUMENT,
                            courseId = courseId,
                            classId = classId,
                            chapterId = chapterId,
                            jobid = "job-$idx",
                            objectId = "obj-$idx",
                            jtoken = "jt-$idx",
                            name = "Doc $idx.pdf",
                            isPassed = done,
                        ),
                    ),
                )
            }

            override suspend fun sendVideoLog(
                client: ChaoxingHttpClient,
                task: ChaoxingVideoTask,
                playingTimeSec: Int,
                event: ChaoxingVideoDragEvent,
            ) = ChaoxingVideoLogResponse(isPassed = true)

            override suspend fun completeDocumentTask(
                client: ChaoxingHttpClient,
                attachment: ChaoxingChapterAttachment,
            ): Boolean {
                completedChapters.add(attachment.chapterId)
                val idx = attachment.chapterId.removePrefix("ch-").toInt()
                if (idx == unlockedStage.get() && idx < 4) {
                    unlockedStage.incrementAndGet()
                }
                return true
            }

            override suspend fun sleep(delayMs: Long) {}
            override fun nowMs(): Long = 1_000_000L
        }

        val client = ChaoxingHttpClient(session = testSession())
        val engine = ChaoxingStudyEngine(
            clientProvider = { client },
            scope = this,
            dependencies = deps,
        )
        engine.startWatch(primaryCourse = course, allCourses = listOf(course))
        advanceUntilIdle()

        assertEquals(setOf("ch-1", "ch-2", "ch-3", "ch-4"), completedChapters)
        assertEquals(4, engine.state.value.completedDocsCount)
        assertFalse(engine.state.value.isWatching)
        assertTrue(scanPasses.get() >= 4, "Should run >2 passes for 4-stage unlock, ran ${scanPasses.get()}")
        assertTrue(scanPasses.get() <= 6, "Should stop adaptively once no new tasks complete, ran ${scanPasses.get()}")
    }
}
