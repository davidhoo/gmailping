import AppKit
import XCTest
import Security
@testable import GmailPingCore

final class AcceptanceTests_Scenarios18_19_AndCore: XCTestCase {
    var env: TestEnvironment!

    override func setUp() {
        super.setUp()
        env = TestEnvironment()
    }

    override func tearDown() {
        env.cleanup()
        super.tearDown()
    }

    private func assertThrowsAsync<T>(
        _ expression: @autoclosure () async throws -> T,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ errorHandler: (Error) -> Void = { _ in }
    ) async {
        do {
            _ = try await expression()
            XCTFail("Expected error not thrown: \(message())", file: file, line: line)
        } catch {
            errorHandler(error)
        }
    }

    // MARK: - 场景 18: 登录项控制与应用生命周期
    func testScenario18_LoginItemAndLifecycle() async throws {
        XCTAssertFalse(env.loginItemManager.isEnabled)
        XCTAssertEqual(env.loginItemManager.status, .notRegistered)

        // 1. First-time app start: automatically enables login item if default prefs has launchAtLogin = true
        let prefs = env.preferencesStorage.loadPreferences()
        XCTAssertFalse(prefs.hasInitializedLoginItem)
        XCTAssertTrue(prefs.launchAtLogin)

        await env.manager.start()
        XCTAssertTrue(env.loginItemManager.isEnabled)
        XCTAssertEqual(env.loginItemManager.status, .enabled)

        let loadedPrefs = env.preferencesStorage.loadPreferences()
        XCTAssertTrue(loadedPrefs.hasInitializedLoginItem)

        // 2. User disables login item in macOS System Settings:
        env.loginItemManager.setStatus(.notRegistered)
        XCTAssertFalse(env.loginItemManager.isEnabled)

        // 3. User modifies other preferences (e.g. check interval): MUST NOT re-register login item!
        var updatedPrefs = env.preferencesStorage.loadPreferences()
        updatedPrefs.checkInterval = .minutes5
        await env.manager.updatePreferences(updatedPrefs)
        XCTAssertFalse(env.loginItemManager.isEnabled, "修改刷新间隔等偏好设置不得重置或强制注册开机启动项")

        // 4. App restarts: start() MUST NOT re-register login item because hasInitializedLoginItem is true!
        await env.manager.start()
        XCTAssertFalse(env.loginItemManager.isEnabled, "应用重新启动不得覆盖用户在系统设置中关闭的开机启动项")

        // 5. Explicit user toggle in app settings:
        try await env.manager.setLaunchAtLogin(true)
        XCTAssertTrue(env.loginItemManager.isEnabled)
        XCTAssertEqual(env.loginItemManager.status, .enabled)

        try await env.manager.setLaunchAtLogin(false)
        XCTAssertFalse(env.loginItemManager.isEnabled)
        XCTAssertEqual(env.loginItemManager.status, .notRegistered)

        // Stop manager
        env.manager.stop()
    }

    // MARK: - 遗留偏好迁移测试：缺少 hasInitializedLoginItem 的旧数据保持已有设置，且启动与修改间隔均不得再次 register
    func testLegacyPreferencesMigration_MissingInitializedField_PreservesSettingsAndPreventsRegister() async throws {
        let suiteName = "test.gmailping.legacy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create UserDefaults test suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let realStorage = UserDefaultsPreferencesStorage(userDefaults: defaults)

        // 1. Construct raw JSON representing old preferences that LACKS hasInitializedLoginItem
        let legacyJson: [String: Any] = [
            "launchAtLogin": true,
            "checkInterval": 300, // 5 minutes
            "showUnreadCount": true,
            "hideCountWhenZero": false,
            "systemNotificationsEnabled": true,
            "notificationSoundEnabled": false,
            "notifyExistingUnreadOnSystemLogin": true
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJson)
        defaults.set(legacyData, forKey: "com.gmailping.preferences")

        // 2. Decode via real UserDefaultsPreferencesStorage
        let loaded = realStorage.loadPreferences()
        XCTAssertEqual(loaded.checkInterval, .minutes5, "旧偏好中的检查间隔必须完整保留")
        XCTAssertFalse(loaded.hideCountWhenZero, "旧偏好中的零未读隐藏设置必须完整保留")
        XCTAssertFalse(loaded.notificationSoundEnabled, "旧偏好中的通知声音设置必须完整保留")
        XCTAssertTrue(loaded.notifyExistingUnreadOnSystemLogin, "旧偏好中的系统登录通知设置必须完整保留")
        XCTAssertTrue(loaded.hasInitializedLoginItem, "旧偏好缺少字段时必须默认置为 true，视为已初始化")

        // 3. Assemble a manager using this real storage and a login item manager in .notRegistered state
        let customLoginItemManager = MockLoginItemManager(initialStatus: .notRegistered)
        let customManager = GmailPingManager(
            accountStorage: env.accountStorage,
            keychainStorage: env.keychainStorage,
            preferencesStorage: realStorage,
            oauthClient: env.oauthClient,
            gmailClient: env.gmailClient,
            notificationService: env.notificationService,
            browserLauncher: env.browserLauncher,
            loginItemManager: customLoginItemManager,
            syncEngine: env.syncEngine
        )

        // 4. Start the manager: must NOT register login item
        await customManager.start()
        XCTAssertFalse(customLoginItemManager.isEnabled, "读出老用户偏好时，start() 绝不能重新 register 覆盖系统设置")
        XCTAssertEqual(customLoginItemManager.status, .notRegistered)

        // 5. Update preferences (e.g. interval): must NOT register login item
        var modified = realStorage.loadPreferences()
        modified.checkInterval = .minutes2
        await customManager.updatePreferences(modified)
        XCTAssertFalse(customLoginItemManager.isEnabled, "修改检查间隔等偏好绝不能触发 register")
        XCTAssertEqual(customLoginItemManager.status, .notRegistered)
        XCTAssertEqual(realStorage.loadPreferences().checkInterval, .minutes2)
    }

    // MARK: - 首次登记失败测试：登记抛错时不得将 hasInitializedLoginItem 标记为完成，后续启动重试成功
    func testLoginItemRegistrationFailure_DoesNotMarkInitialized_AllowsSubsequentRetry() async throws {
        // 1. Fresh preferences with hasInitializedLoginItem = false
        var prefs = AppPreferences()
        prefs.launchAtLogin = true
        prefs.hasInitializedLoginItem = false
        env.preferencesStorage.savePreferences(prefs)

        // 2. Mock registration failure (e.g. SMAppService error)
        env.loginItemManager.setStatus(.notRegistered)
        env.loginItemManager.shouldThrowOnSetEnabled = true

        // 3. First start fails to register
        await env.manager.start()
        XCTAssertFalse(env.loginItemManager.isEnabled)
        XCTAssertEqual(env.loginItemManager.status, .notRegistered)

        // 4. CRITICAL: hasInitializedLoginItem MUST remain false
        let prefsAfterFail = env.preferencesStorage.loadPreferences()
        XCTAssertFalse(prefsAfterFail.hasInitializedLoginItem, "登记失败时严禁将 hasInitializedLoginItem 标记为 true")

        // 5. System issue resolved, registration succeeds on second launch
        env.loginItemManager.shouldThrowOnSetEnabled = false
        await env.manager.start()

        XCTAssertTrue(env.loginItemManager.isEnabled, "系统故障恢复后，下次启动必须重试并成功登记")
        XCTAssertEqual(env.loginItemManager.status, .enabled)

        let prefsAfterSuccess = env.preferencesStorage.loadPreferences()
        XCTAssertTrue(prefsAfterSuccess.hasInitializedLoginItem, "登记成功后必须将 hasInitializedLoginItem 标记为 true")

        // 6. User disables in macOS system settings, restart must not re-register
        env.loginItemManager.setStatus(.notRegistered)
        await env.manager.start()
        XCTAssertFalse(env.loginItemManager.isEnabled, "已初始化后，再次启动不得覆盖用户的系统设置")
    }

    // MARK: - 场景 19: 菜单栏图标规范与渲染属性
    func testScenario19_MenuBarIconProperties() {
        let icon = MenuBarIcon.makeEnvelopeIcon()
        XCTAssertTrue(icon.isTemplate, "独立信封菜单栏图标必须使用模板渲染以自适应系统浅色/深色外观")
        XCTAssertEqual(icon.size.width, 18.0)
        XCTAssertEqual(icon.size.height, 18.0)
    }

    func testUnreadBadgeAppearanceAndWhenItShows() {
        let account = Account(googleSub: "sub", email: "a@example.com")
        func state(count: Int?, titleCountHidden: Bool = false) -> MenuBarDisplayState {
            var snapshot: AccountSnapshot?
            if let count {
                var snap = AccountSnapshot(accountId: account.id)
                snap.unreadCount = count
                snap.lastSuccessTime = Date()
                snapshot = snap
            }
            var prefs = AppPreferences()
            prefs.showUnreadCount = !titleCountHidden
            return MenuBarStateCalculator.computeDisplayState(
                accounts: [account],
                defaultAccountId: account.id,
                snapshots: snapshot.map { [account.id: $0] } ?? [:],
                preferences: prefs
            )
        }

        let two = state(count: 2)
        XCTAssertTrue(two.showsUnreadBadge)
        XCTAssertEqual(two.unreadBadgeText, "2")
        XCTAssertEqual(two.title, " 2")

        let capped = state(count: 120)
        XCTAssertEqual(capped.unreadBadgeText, "99+")

        let hidden = state(count: 4, titleCountHidden: true)
        XCTAssertTrue(hidden.showsUnreadBadge)
        XCTAssertEqual(hidden.unreadBadgeText, "")

        let zero = state(count: 0)
        XCTAssertFalse(zero.showsUnreadBadge)
        XCTAssertEqual(zero.unreadBadgeText, "")

        let waiting = state(count: nil)
        XCTAssertFalse(waiting.showsUnreadBadge)
        XCTAssertEqual(waiting.title, " 等待同步")

        let badge = MenuBarIcon.makeUnreadBadge(countText: "2")
        let wider = MenuBarIcon.makeUnreadBadge(countText: "99+")
        let iconOnly = MenuBarIcon.makeUnreadBadge(countText: "")
        XCTAssertFalse(badge.isTemplate, "未读胶囊必须保留蓝色和深色，不能当作模板图标被系统重新着色")
        XCTAssertEqual(badge.size.height, MenuBarIcon.unreadBadgeHeight)
        XCTAssertGreaterThan(wider.size.width, badge.size.width)
        XCTAssertGreaterThan(badge.size.width, iconOnly.size.width)

        let colors = badgeColors(badge)
        XCTAssertGreaterThan(colors.blue, 12, "蓝色信封")
        XCTAssertGreaterThan(colors.dark, 40, "深色胶囊背景")
        XCTAssertGreaterThan(colors.white, 8, "白色未读数字")
        XCTAssertLessThan(colors.blueCenterX, colors.whiteCenterX, "数字排在信封右侧")

        let iconOnlyColors = badgeColors(iconOnly)
        XCTAssertGreaterThan(iconOnlyColors.blue, 12)
        XCTAssertGreaterThan(iconOnlyColors.dark, 20)
    }

    private func badgeColors(_ image: NSImage) -> (blue: Int, dark: Int, white: Int, blueCenterX: CGFloat, whiteCenterX: CGFloat) {
        let scale: CGFloat = 2
        let pixelsWide = max(1, Int((image.size.width * scale).rounded()))
        let pixelsHigh = max(1, Int((image.size.height * scale).rounded()))
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()

        var blue = 0
        var dark = 0
        var white = 0
        var blueX = 0
        var whiteX = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.5 else { continue }
                let r = color.redComponent
                let g = color.greenComponent
                let b = color.blueComponent
                if b > 0.75 && b > r + 0.35 && b > g + 0.2 {
                    blue += 1
                    blueX += x
                } else if r > 0.85 && g > 0.85 && b > 0.85 {
                    white += 1
                    whiteX += x
                } else if r < 0.2 && g < 0.25 && b < 0.3 {
                    dark += 1
                }
            }
        }
        let blueCenter = blue > 0 ? CGFloat(blueX) / CGFloat(blue) : 0
        let whiteCenter = white > 0 ? CGFloat(whiteX) / CGFloat(white) : 0
        return (blue, dark, white, blueCenter, whiteCenter)
    }

    // MARK: - PKCE RFC 7636 官方测试向量验证
    func testPKCE_RFC7636_TestVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let challenge = PKCE.generateCodeChallenge(from: verifier)
        XCTAssertEqual(challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    // MARK: - Keychain 存储与孤立条目清理
    func testKeychainAndOrphanCleanup() async throws {
        let (accountA, _) = try await env.accountStorage.addOrUpdateAccount(googleSub: "sub_A", email: "a@example.com")
        let tokenA = OAuthToken(
            accountId: accountA.id,
            accessToken: "token_A",
            refreshToken: "refresh_A",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try env.keychainStorage.saveToken(tokenA)

        // Add orphan token in Keychain
        let orphanId = UUID()
        let orphanToken = OAuthToken(
            accountId: orphanId,
            accessToken: "orphan_token",
            refreshToken: "orphan_refresh",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try env.keychainStorage.saveToken(orphanToken)

        var allIds = try env.keychainStorage.allStoredAccountIds()
        XCTAssertTrue(allIds.contains(orphanId))
        XCTAssertTrue(allIds.contains(accountA.id))

        // Run cleanup
        try await env.accountStorage.cleanupOrphans(keychain: env.keychainStorage)

        allIds = try env.keychainStorage.allStoredAccountIds()
        XCTAssertFalse(allIds.contains(orphanId), "孤立凭据应在启动时被清理")
        XCTAssertTrue(allIds.contains(accountA.id), "有效账号凭据应保留")
    }

    // MARK: - 新账号缺失 Refresh Token 拒绝连接
    func testMissingRefreshToken_RejectsAccountConnection() async throws {
        env.browserLauncher.autoCallback = true
        // OAuth response has NO refresh token
        env.oauthClient.exchangeResult = .success(TokenExchangeResult(
            accessToken: "valid_access_token",
            refreshToken: nil, // Missing!
            expiresAt: Date().addingTimeInterval(3600),
            googleSub: "sub_new_user",
            emailFromIdToken: "new@example.com"
        ))

        let coordinator = OAuthFlowCoordinator(
            oauthClient: env.oauthClient,
            gmailClient: env.gmailClient,
            keychainStorage: env.keychainStorage,
            accountStorage: env.accountStorage,
            browserLauncher: env.browserLauncher,
            syncEngine: env.syncEngine
        )

        do {
            _ = try await coordinator.addAccountFlow()
            XCTFail("Missing refresh token must throw error")
        } catch OAuthError.missingRefreshToken {
            // Expected!
        }

        // Verify account was NOT published to directory
        let dir = try await env.accountStorage.loadDirectory()
        XCTAssertFalse(dir.accounts.contains(where: { $0.googleSub == "sub_new_user" }), "缺少 refresh token 的账号不得出现在账号列表中")
    }

    // MARK: - ID Token 严格校验（算法、签名、发行方、受众、过期时间、Nonce、权限范围）
    func testIDTokenValidation_StrictChecks() async throws {
        let client = GoogleOAuthClient(clientId: "test_client_id")

        // Helper to craft base64url string
        func toBase64URL(_ data: Data) -> String {
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }

        // Generate real RSA 2048 keypairs for testing
        let keyGenParams: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048
        ]
        var cfError: Unmanaged<CFError>?
        guard let privKey = SecKeyCreateRandomKey(keyGenParams as CFDictionary, &cfError),
              let pubKey = SecKeyCopyPublicKey(privKey),
              let wrongPrivKey = SecKeyCreateRandomKey(keyGenParams as CFDictionary, &cfError),
              let wrongPubKey = SecKeyCopyPublicKey(wrongPrivKey) else {
            XCTFail("Failed to generate RSA test keys: \(String(describing: cfError))")
            return
        }

        func signJWT(header: [String: Any]? = nil, payload: [String: Any], key: SecKey) throws -> String {
            let h = header ?? ["alg": "RS256", "typ": "JWT", "kid": "key_1"]
            let hData = try JSONSerialization.data(withJSONObject: h)
            let pData = try JSONSerialization.data(withJSONObject: payload)
            let hStr = toBase64URL(hData)
            let pStr = toBase64URL(pData)
            let signedContent = "\(hStr).\(pStr)"
            guard let signedData = signedContent.data(using: .utf8) else {
                fatalError("Data encoding failed")
            }
            var signError: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(
                key,
                .rsaSignatureMessagePKCS1v15SHA256,
                signedData as CFData,
                &signError
            ) as Data? else {
                throw signError!.takeRetainedValue() as Error
            }
            return "\(signedContent).\(toBase64URL(signature))"
        }

        func makeUnsignedJWT(header: [String: Any]? = nil, payload: [String: Any], signature: String) -> String {
            let h = header ?? ["alg": "RS256", "typ": "JWT", "kid": "key_1"]
            let hData = try! JSONSerialization.data(withJSONObject: h)
            let pData = try! JSONSerialization.data(withJSONObject: payload)
            let hStr = toBase64URL(hData)
            let pStr = toBase64URL(pData)
            return "\(hStr).\(pStr).\(signature)"
        }

        client.publicKeyProvider = { _ in pubKey }

        let basePayload: [String: Any] = [
            "sub": "12345",
            "iss": "https://accounts.google.com",
            "aud": "test_client_id",
            "exp": Date().addingTimeInterval(3600).timeIntervalSince1970,
            "nonce": "valid_nonce",
            "email": "user@example.com"
        ]

        // 1. Rejects 'none' algorithm
        let noneAlgJWT = makeUnsignedJWT(header: ["alg": "none", "typ": "JWT"], payload: basePayload, signature: "c2lnbmF0dXJl")
        await assertThrowsAsync(try await client.parseAndValidateIDToken(noneAlgJWT, expectedNonce: "valid_nonce")) { error in
            if case let OAuthError.invalidIDToken(reason) = error {
                XCTAssertTrue(reason.contains("none"), "Expected rejection of 'none' alg, got: \(reason)")
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 2. Rejects missing or empty signature
        let emptySigJWT = makeUnsignedJWT(payload: basePayload, signature: "")
        await assertThrowsAsync(try await client.parseAndValidateIDToken(emptySigJWT, expectedNonce: "valid_nonce"))

        // 3. Rejects invalid fake signature string
        let fakeSigJWT = makeUnsignedJWT(payload: basePayload, signature: "c2lnbmF0dXJl")
        await assertThrowsAsync(try await client.parseAndValidateIDToken(fakeSigJWT, expectedNonce: "valid_nonce")) { error in
            if case let OAuthError.invalidIDToken(reason) = error {
                XCTAssertTrue(reason.contains("RS256 签名校验失败"), "Expected signature verification failure, got: \(reason)")
            }
        }

        // 4. Rejects signature signed with wrong private key
        let wrongSignedJWT = try signJWT(payload: basePayload, key: wrongPrivKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(wrongSignedJWT, expectedNonce: "valid_nonce")) { error in
            if case let OAuthError.invalidIDToken(reason) = error {
                XCTAssertTrue(reason.contains("RS256 签名校验失败"), "Expected signature verification failure with wrong key, got: \(reason)")
            }
        }

        let validSignedJWT = try signJWT(payload: basePayload, key: privKey)

        // 4b. Rejects valid signature when verified against wrong public key
        await assertThrowsAsync(try await client.parseAndValidateIDToken(validSignedJWT, expectedNonce: "valid_nonce", publicKey: wrongPubKey)) { error in
            if case let OAuthError.invalidIDToken(reason) = error {
                XCTAssertTrue(reason.contains("RS256 签名校验失败"), "Verifying with wrong public key must fail, got: \(reason)")
            }
        }

        // 5. Rejects tampered signature (flip bytes)
        let parts = validSignedJWT.components(separatedBy: ".")
        var sigChars = Array(parts[2])
        if !sigChars.isEmpty {
            sigChars[0] = (sigChars[0] == "A") ? "B" : "A"
        }
        let tamperedSigJWT = "\(parts[0]).\(parts[1]).\(String(sigChars))"
        await assertThrowsAsync(try await client.parseAndValidateIDToken(tamperedSigJWT, expectedNonce: "valid_nonce")) { error in
            if case let OAuthError.invalidIDToken(reason) = error {
                XCTAssertTrue(reason.contains("RS256 签名校验失败"), "Tampered signature must fail verification, got: \(reason)")
            }
        }

        // 6. Rejects missing audience (aud)
        var missingAudPayload = basePayload
        missingAudPayload.removeValue(forKey: "aud")
        let missingAudJWT = try signJWT(payload: missingAudPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(missingAudJWT, expectedNonce: "valid_nonce"))

        // 7. Rejects audience mismatch
        var wrongAudPayload = basePayload
        wrongAudPayload["aud"] = "other_client_id"
        let wrongAudJWT = try signJWT(payload: wrongAudPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(wrongAudJWT, expectedNonce: "valid_nonce"))

        // 8. Rejects missing expiration (exp)
        var missingExpPayload = basePayload
        missingExpPayload.removeValue(forKey: "exp")
        let missingExpJWT = try signJWT(payload: missingExpPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(missingExpJWT, expectedNonce: "valid_nonce"))

        // 9. Rejects expired token
        var expiredPayload = basePayload
        expiredPayload["exp"] = Date().addingTimeInterval(-3600).timeIntervalSince1970
        let expiredJWT = try signJWT(payload: expiredPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(expiredJWT, expectedNonce: "valid_nonce"))

        // 10. Rejects invalid issuer
        var badIssPayload = basePayload
        badIssPayload["iss"] = "https://evil.com"
        let badIssJWT = try signJWT(payload: badIssPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(badIssJWT, expectedNonce: "valid_nonce"))

        // 11. Rejects missing issuer
        var missingIssPayload = basePayload
        missingIssPayload.removeValue(forKey: "iss")
        let missingIssJWT = try signJWT(payload: missingIssPayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(missingIssJWT, expectedNonce: "valid_nonce"))

        // 12. Rejects nonce mismatch
        var mismatchNoncePayload = basePayload
        mismatchNoncePayload["nonce"] = "wrong_nonce"
        let mismatchNonceJWT = try signJWT(payload: mismatchNoncePayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(mismatchNonceJWT, expectedNonce: "expected_nonce"))

        // 13. Rejects missing nonce
        var missingNoncePayload = basePayload
        missingNoncePayload.removeValue(forKey: "nonce")
        let missingNonceJWT = try signJWT(payload: missingNoncePayload, key: privKey)
        await assertThrowsAsync(try await client.parseAndValidateIDToken(missingNonceJWT, expectedNonce: "valid_nonce"))

        // 14. Real cryptographic valid token passes!
        let validResult = try await client.parseAndValidateIDToken(validSignedJWT, expectedNonce: "valid_nonce")
        XCTAssertEqual(validResult.sub, "12345")
        XCTAssertEqual(validResult.email, "user@example.com")

        // 15. Scope verification: exchangeCode must strictly require gmail.metadata
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOAuthURLProtocol.self]
        let customSession = URLSession(configuration: config)
        let testClient = GoogleOAuthClient(clientId: "test_client_id", session: customSession)
        testClient.publicKeyProvider = { _ in pubKey }

        // Mock 15a: Missing gmail.metadata in scope
        MockOAuthURLProtocol.responseHandler = { _ in
            let body: [String: Any] = [
                "access_token": "at_123",
                "refresh_token": "rt_123",
                "expires_in": 3600,
                "id_token": validSignedJWT,
                "scope": "openid https://mail.google.com/"
            ]
            let data = try! JSONSerialization.data(withJSONObject: body)
            let resp = HTTPURLResponse(url: URL(string: "https://oauth2.googleapis.com/token")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }
        await assertThrowsAsync(try await testClient.exchangeCode(code: "c", codeVerifier: "v", redirectURI: "http://127.0.0.1:8080", expectedNonce: "valid_nonce")) { error in
            guard case OAuthError.insufficientScopes = error else {
                XCTFail("Expected insufficientScopes error, got: \(error)")
                return
            }
        }

        // Mock 15b: Scope contains gmail.metadata -> passes
        MockOAuthURLProtocol.responseHandler = { _ in
            let body: [String: Any] = [
                "access_token": "at_123",
                "refresh_token": "rt_123",
                "expires_in": 3600,
                "id_token": validSignedJWT,
                "scope": "openid https://www.googleapis.com/auth/gmail.metadata"
            ]
            let data = try! JSONSerialization.data(withJSONObject: body)
            let resp = HTTPURLResponse(url: URL(string: "https://oauth2.googleapis.com/token")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, data)
        }
        let exchangeRes = try await testClient.exchangeCode(code: "c", codeVerifier: "v", redirectURI: "http://127.0.0.1:8080", expectedNonce: "valid_nonce")
        XCTAssertEqual(exchangeRes.accessToken, "at_123")
    }

    // MARK: - 任务取消（如休眠/退出）测试：保留 Snapshot，不标记离线，不触发退避重试，支持立即同步
    func testCancellationDuringSync_PreservesSnapshotAndAllowsImmediateCheck() async throws {
        let (account, _) = try await env.accountStorage.addOrUpdateAccount(googleSub: "sub_cancel_test", email: "cancel_test@example.com")
        
        let token = OAuthToken(
            accountId: account.id,
            accessToken: "valid_token",
            refreshToken: "valid_refresh",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try env.keychainStorage.saveToken(token)

        // 1. Initial baseline sync
        await env.gmailClient.setProfileResult(.success(GmailProfile(emailAddress: "cancel_test@example.com", historyId: "100")))
        await env.gmailClient.setInboxLabelResult(.success(GmailLabel(id: "INBOX", name: "INBOX", messagesUnread: 2)))
        await env.syncEngine.syncAccount(accountId: account.id)

        let initialSnap = try await env.accountStorage.loadSnapshot(for: account.id)
        XCTAssertEqual(initialSnap?.unreadCount, 2)
        XCTAssertFalse(initialSnap?.isOffline ?? true)
        XCTAssertNil(initialSnap?.lastErrorReason)
        XCTAssertEqual(initialSnap?.historyId, "100")

        // 2. Set mock delay so next sync remains in-flight during listHistory
        await env.gmailClient.setHistoryDelay(nanoseconds: 500_000_000) // 0.5s

        // 3. Launch sync in a Task and cancel it shortly after start
        let syncTask = Task {
            await env.syncEngine.syncAccount(accountId: account.id)
        }
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        syncTask.cancel()
        _ = await syncTask.value

        // 4. Verify post-cancellation state: snapshot is intact, NOT marked offline, NO backoff
        let postCancelSnap = try await env.accountStorage.loadSnapshot(for: account.id)
        XCTAssertEqual(postCancelSnap?.unreadCount, 2, "被取消的任务应保留原有未读计数")
        XCTAssertFalse(postCancelSnap?.isOffline ?? true, "被取消的任务不得将账号置为离线状态")
        XCTAssertNil(postCancelSnap?.lastErrorReason, "被取消的任务不得产生错误原因")

        let retryTime = await env.syncEngine.getNextRetryTime(accountId: account.id)
        XCTAssertNil(retryTime, "被取消的任务不得计算退避等待时间")

        let (isReady, reason) = await env.syncEngine.isReadyForSync(accountId: account.id)
        XCTAssertTrue(isReady, "取消后账号必须处于立即可同步状态以支持唤醒检查，失败原因: \(reason ?? "")")

        // 5. Subsequent sync without delay succeeds immediately
        await env.gmailClient.setHistoryDelay(nanoseconds: 0)
        await env.gmailClient.setHistoryResponse(startHistoryId: "100", result: .success(GmailHistoryListResponse(history: [], nextPageToken: nil, historyId: "105")))
        await env.gmailClient.setInboxLabelResult(.success(GmailLabel(id: "INBOX", name: "INBOX", messagesUnread: 3)))
        await env.syncEngine.syncAccount(accountId: account.id)

        let finalSnap = try await env.accountStorage.loadSnapshot(for: account.id)
        XCTAssertEqual(finalSnap?.unreadCount, 3)
        XCTAssertEqual(finalSnap?.historyId, "105")
        XCTAssertFalse(finalSnap?.isOffline ?? true)
    }
}

final class MockOAuthURLProtocol: URLProtocol {
    static var responseHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.responseHandler else { return }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
