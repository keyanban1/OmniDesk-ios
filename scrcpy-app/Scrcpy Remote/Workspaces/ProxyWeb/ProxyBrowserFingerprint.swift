//
//  ProxyBrowserFingerprint.swift
//  OmniDesk
//
//  Ephemeral browser fingerprint profile & deterministic WebKit JS spoofing
//  generator for ProxyWeb's Incognito mode.
//

import Foundation

enum ProxyFingerprintResetMode: String, Sendable {
    case reloadCurrentTabs
    case freshBlankSession
}

struct ProxyFingerprintTimezoneOption: Identifiable, Hashable, Sendable {
    let id: String       // "system" or IANA identifier (e.g. "America/New_York")
    let label: String

    static let systemID = "system"

    static let presets: [ProxyFingerprintTimezoneOption] = [
        .init(id: systemID, label: "跟随系统（默认）"),
        .init(id: "America/New_York", label: "美东 · 纽约 (New York)"),
        .init(id: "America/Los_Angeles", label: "美西 · 洛杉矶 (Los Angeles)"),
        .init(id: "Europe/London", label: "英国 · 伦敦 (London)"),
        .init(id: "Europe/Berlin", label: "德国 · 法兰克福/柏林 (Berlin)"),
        .init(id: "Asia/Tokyo", label: "日本 · 东京 (Tokyo)"),
        .init(id: "Asia/Singapore", label: "新加坡 (Singapore)"),
        .init(id: "Asia/Hong_Kong", label: "中国香港 (Hong Kong)"),
        .init(id: "Asia/Taipei", label: "中国台湾 · 台北 (Taipei)"),
        .init(id: "Asia/Shanghai", label: "中国上海 (Shanghai)"),
        .init(id: "Australia/Sydney", label: "澳大利亚 · 悉尼 (Sydney)"),
        .init(id: "UTC", label: "协调世界时 (UTC)")
    ]

    static func label(for id: String) -> String {
        presets.first(where: { $0.id == id })?.label ?? id
    }
}

struct ProxyFingerprintLanguageOption: Identifiable, Hashable, Sendable {
    let id: String               // "system" or BCP-47 primary tag
    let label: String
    let languages: [String]
    let acceptLanguage: String

    static let systemID = "system"

    static let presets: [ProxyFingerprintLanguageOption] = [
        .init(id: systemID, label: "跟随系统（默认）", languages: [], acceptLanguage: ""),
        .init(id: "en-US", label: "English (US) · en-US", languages: ["en-US", "en"], acceptLanguage: "en-US,en;q=0.9"),
        .init(id: "en-GB", label: "English (UK) · en-GB", languages: ["en-GB", "en"], acceptLanguage: "en-GB,en;q=0.9"),
        .init(id: "ja-JP", label: "日本語 · ja-JP", languages: ["ja-JP", "ja", "en-US"], acceptLanguage: "ja-JP,ja;q=0.9,en-US;q=0.8,en;q=0.7"),
        .init(id: "zh-HK", label: "繁體中文 (香港) · zh-HK", languages: ["zh-HK", "zh-Hant", "en-US"], acceptLanguage: "zh-HK,zh-TW;q=0.9,zh;q=0.8,en;q=0.7"),
        .init(id: "zh-TW", label: "繁體中文 (台灣) · zh-TW", languages: ["zh-TW", "zh-Hant", "en-US"], acceptLanguage: "zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7"),
        .init(id: "zh-CN", label: "简体中文 · zh-CN", languages: ["zh-CN", "zh", "en-US"], acceptLanguage: "zh-CN,zh;q=0.9,en;q=0.8"),
        .init(id: "de-DE", label: "Deutsch · de-DE", languages: ["de-DE", "de", "en-US"], acceptLanguage: "de-DE,de;q=0.9,en;q=0.8"),
        .init(id: "fr-FR", label: "Français · fr-FR", languages: ["fr-FR", "fr", "en-US"], acceptLanguage: "fr-FR,fr;q=0.9,en;q=0.8"),
        .init(id: "ko-KR", label: "한국어 · ko-KR", languages: ["ko-KR", "ko", "en-US"], acceptLanguage: "ko-KR,ko;q=0.9,en;q=0.8")
    ]

    static func find(_ id: String) -> ProxyFingerprintLanguageOption? {
        presets.first(where: { $0.id == id })
    }

    static func label(for id: String) -> String {
        find(id)?.label ?? id
    }
}

struct ProxyBrowserFingerprintProfile: Equatable, Sendable {
    let id: String
    let seed: UInt32
    let createdAt: Date

    let mobileOSVersionToken: String     // e.g. "18_3_1"
    let mobileSafariVersion: String      // e.g. "18.3"
    let mobileBuild: String              // e.g. "15E148"
    let desktopSafariVersion: String     // e.g. "18.3"

    let mobileScreenWidth: Int
    let mobileScreenHeight: Int
    let desktopScreenWidth: Int
    let desktopScreenHeight: Int

    let hardwareConcurrency: Int
    let mobileWebGLRenderer: String
    let desktopWebGLRenderer: String
    let rectNoiseX: Double
    let rectNoiseY: Double

    var timezoneId: String
    var languageId: String
    var blockWebRTC: Bool

    private struct MobilePreset {
        let osToken: String
        let safariVer: String
        let build: String
    }

    private struct ScreenPreset {
        let width: Int
        let height: Int
    }

    private static let mobileUAPresets: [MobilePreset] = [
        .init(osToken: "17_5_1", safariVer: "17.5", build: "15E148"),
        .init(osToken: "17_6_1", safariVer: "17.6", build: "15E148"),
        .init(osToken: "17_7", safariVer: "17.7", build: "15E148"),
        .init(osToken: "18_0_1", safariVer: "18.0", build: "15E148"),
        .init(osToken: "18_1_1", safariVer: "18.1", build: "15E148"),
        .init(osToken: "18_2", safariVer: "18.2", build: "15E148"),
        .init(osToken: "18_3_1", safariVer: "18.3", build: "15E148"),
        .init(osToken: "18_4", safariVer: "18.4", build: "15E148"),
        .init(osToken: "18_5", safariVer: "18.5", build: "15E148")
    ]

    private static let desktopSafariVersions: [String] = [
        "17.5", "17.6", "18.0", "18.1", "18.2", "18.3", "18.4", "18.5"
    ]

    private static let mobileScreens: [ScreenPreset] = [
        .init(width: 390, height: 844),
        .init(width: 393, height: 852),
        .init(width: 402, height: 874),
        .init(width: 414, height: 896),
        .init(width: 428, height: 926),
        .init(width: 430, height: 932),
        .init(width: 440, height: 956)
    ]

    private static let desktopScreens: [ScreenPreset] = [
        .init(width: 1440, height: 900),
        .init(width: 1512, height: 982),
        .init(width: 1680, height: 1050),
        .init(width: 1728, height: 1117),
        .init(width: 1920, height: 1080)
    ]

    private static let mobileGPUs: [String] = [
        "Apple GPU",
        "Apple A15 GPU",
        "Apple A16 GPU",
        "Apple A17 Pro GPU",
        "Apple A18 GPU"
    ]

    private static let desktopGPUs: [String] = [
        "Apple GPU",
        "Apple M1",
        "Apple M2",
        "Apple M3",
        "Apple M4"
    ]

    private static let coreCounts: [Int] = [4, 6, 8]

    static func generate(
        timezoneId: String = ProxyFingerprintTimezoneOption.systemID,
        languageId: String = ProxyFingerprintLanguageOption.systemID,
        blockWebRTC: Bool = true,
        excludingSeed previousSeed: UInt32? = nil
    ) -> ProxyBrowserFingerprintProfile {
        var seed = UInt32.random(in: 1...UInt32.max)
        if let prev = previousSeed, seed == prev {
            seed = prev &+ 0x9E37_79B9
            if seed == 0 { seed = 1 }
        }

        let shortID = String(format: "%04X", seed & 0xFFFF)
        let mobileUA = mobileUAPresets.randomElement() ?? mobileUAPresets[0]
        let desktopVer = desktopSafariVersions.randomElement() ?? "18.3"
        let mScreen = mobileScreens.randomElement() ?? mobileScreens[0]
        let dScreen = desktopScreens.randomElement() ?? desktopScreens[0]
        let cores = coreCounts.randomElement() ?? 6
        let mGPU = mobileGPUs.randomElement() ?? "Apple GPU"
        let dGPU = desktopGPUs.randomElement() ?? "Apple GPU"

        let rNoiseX = Double.random(in: 0.00008...0.00048) * (Bool.random() ? 1.0 : -1.0)
        let rNoiseY = Double.random(in: 0.00008...0.00048) * (Bool.random() ? 1.0 : -1.0)

        return ProxyBrowserFingerprintProfile(
            id: shortID,
            seed: seed,
            createdAt: Date(),
            mobileOSVersionToken: mobileUA.osToken,
            mobileSafariVersion: mobileUA.safariVer,
            mobileBuild: mobileUA.build,
            desktopSafariVersion: desktopVer,
            mobileScreenWidth: mScreen.width,
            mobileScreenHeight: mScreen.height,
            desktopScreenWidth: dScreen.width,
            desktopScreenHeight: dScreen.height,
            hardwareConcurrency: cores,
            mobileWebGLRenderer: mGPU,
            desktopWebGLRenderer: dGPU,
            rectNoiseX: rNoiseX,
            rectNoiseY: rNoiseY,
            timezoneId: timezoneId,
            languageId: languageId,
            blockWebRTC: blockWebRTC
        )
    }

    func userAgent(isDesktop: Bool) -> String {
        if isDesktop {
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(desktopSafariVersion) Safari/605.1.15"
        }
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(mobileOSVersionToken) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(mobileSafariVersion) Mobile/\(mobileBuild) Safari/604.1"
    }

    func acceptLanguageHeader() -> String? {
        guard languageId != ProxyFingerprintLanguageOption.systemID,
              let preset = ProxyFingerprintLanguageOption.find(languageId),
              !preset.acceptLanguage.isEmpty else {
            return nil
        }
        return preset.acceptLanguage
    }

    func summaryTitle(isDesktop: Bool) -> String {
        if isDesktop {
            return "macOS Safari \(desktopSafariVersion)"
        }
        return "iOS \(mobileOSVersionToken.replacingOccurrences(of: "_", with: ".")) Safari \(mobileSafariVersion)"
    }

    func screenSummary(isDesktop: Bool) -> String {
        if isDesktop {
            return "\(desktopScreenWidth)×\(desktopScreenHeight)"
        }
        return "\(mobileScreenWidth)×\(mobileScreenHeight)"
    }

    func webGLRenderer(isDesktop: Bool) -> String {
        isDesktop ? desktopWebGLRenderer : mobileWebGLRenderer
    }

    /// Generates an ES5-safe stealth spoofing script injected at `.atDocumentStart`
    /// into all frames of an Incognito WKWebView.
    func makeInjectionScript(isDesktop: Bool) -> String {
        var configObj: [String: Any] = [
            "seed": Int64(seed),
            "platform": isDesktop ? "MacIntel" : "iPhone",
            "maxTouchPoints": isDesktop ? 0 : 5,
            "hardwareConcurrency": hardwareConcurrency,
            "screenWidth": isDesktop ? desktopScreenWidth : mobileScreenWidth,
            "screenHeight": isDesktop ? desktopScreenHeight : mobileScreenHeight,
            "webglVendor": "Apple Inc.",
            "webglRenderer": webGLRenderer(isDesktop: isDesktop),
            "rectNoiseX": rectNoiseX,
            "rectNoiseY": rectNoiseY,
            "blockWebRTC": blockWebRTC
        ]

        if languageId != ProxyFingerprintLanguageOption.systemID,
           let langPreset = ProxyFingerprintLanguageOption.find(languageId),
           !langPreset.languages.isEmpty {
            configObj["language"] = langPreset.id
            configObj["languages"] = langPreset.languages
        }

        if timezoneId != ProxyFingerprintTimezoneOption.systemID,
           let tz = TimeZone(identifier: timezoneId) {
            configObj["timezone"] = tz.identifier
            // JS Date.prototype.getTimezoneOffset() returns minutes WEST of UTC (inverted sign vs secondsFromGMT).
            configObj["tzOffsetMinutes"] = -(tz.secondsFromGMT() / 60)
        }

        let cfgJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: configObj, options: []),
           let str = String(data: data, encoding: .utf8) {
            cfgJSON = str
        } else {
            cfgJSON = "{}"
        }

        return """
        (function() {
            var cfg = \(cfgJSON);
            if (!cfg || !cfg.seed) return;
            if (window.__omniDeskFPSeed === cfg.seed) return;
            window.__omniDeskFPSeed = cfg.seed;

            // 1. Native-code toString masking
            var nativeMap = typeof WeakMap === 'function' ? new WeakMap() : null;
            var origFnToString = Function.prototype.toString;
            function maskNative(fn, name) {
                if (nativeMap && typeof fn === 'function') {
                    nativeMap.set(fn, 'function ' + (name || '') + '() { [native code] }');
                }
                return fn;
            }
            if (nativeMap) {
                try {
                    var patchedToString = function toString() {
                        if (nativeMap.has(this)) return nativeMap.get(this);
                        return origFnToString.apply(this, arguments);
                    };
                    maskNative(patchedToString, 'toString');
                    Object.defineProperty(Function.prototype, 'toString', {
                        value: patchedToString,
                        writable: true,
                        configurable: true
                    });
                } catch (e) {}
            }

            // 2. Deterministic PRNG (mulberry32) so values stay stable within one session
            function makeRng(seed) {
                var a = (seed >>> 0) || 1;
                return function() {
                    a = (a + 0x6D2B79F5) >>> 0;
                    var t = Math.imul(a ^ (a >>> 15), 1 | a);
                    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
                    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
                };
            }

            function defineGetter(proto, inst, prop, getter) {
                maskNative(getter, 'get ' + prop);
                var desc = { get: getter, configurable: true, enumerable: true };
                try {
                    if (proto) {
                        Object.defineProperty(proto, prop, desc);
                        return;
                    }
                } catch (e) {}
                try {
                    if (inst) {
                        Object.defineProperty(inst, prop, desc);
                    }
                } catch (e) {}
            }

            // 3. Navigator properties
            try {
                var navProto = typeof Navigator !== 'undefined' ? Navigator.prototype : null;
                defineGetter(navProto, navigator, 'hardwareConcurrency', function() { return cfg.hardwareConcurrency; });
                defineGetter(navProto, navigator, 'platform', function() { return cfg.platform; });
                defineGetter(navProto, navigator, 'maxTouchPoints', function() { return cfg.maxTouchPoints; });
                defineGetter(navProto, navigator, 'webdriver', function() { return false; });
                defineGetter(navProto, navigator, 'doNotTrack', function() { return null; });

                if (cfg.language && cfg.languages && cfg.languages.length) {
                    var frozenLangs = Object.freeze(cfg.languages.slice());
                    defineGetter(navProto, navigator, 'language', function() { return cfg.language; });
                    defineGetter(navProto, navigator, 'languages', function() { return frozenLangs; });
                }
            } catch (e) {}

            // 4. Screen dimensions (keep window.innerWidth/innerHeight untouched so layout never breaks)
            try {
                var scrProto = typeof Screen !== 'undefined' ? Screen.prototype : null;
                defineGetter(scrProto, screen, 'width', function() { return cfg.screenWidth; });
                defineGetter(scrProto, screen, 'height', function() { return cfg.screenHeight; });
                defineGetter(scrProto, screen, 'availWidth', function() { return cfg.screenWidth; });
                defineGetter(scrProto, screen, 'availHeight', function() { return cfg.screenHeight; });
                defineGetter(scrProto, screen, 'colorDepth', function() { return 24; });
                defineGetter(scrProto, screen, 'pixelDepth', function() { return 24; });
            } catch (e) {}

            // 5. Canvas 2D deterministic micro-noise
            try {
                var origGetImageData = CanvasRenderingContext2D.prototype.getImageData;
                var origToDataURL = HTMLCanvasElement.prototype.toDataURL;
                var origToBlob = HTMLCanvasElement.prototype.toBlob;

                function applyCanvasNoise(imageData, w, h) {
                    if (!imageData || !imageData.data || imageData.data.length < 4) return;
                    var data = imageData.data;
                    var totalPixels = Math.floor(data.length / 4);
                    var rng = makeRng((cfg.seed ^ ((w * 73856093) ^ (h * 19349663))) >>> 0);
                    var samples = Math.min(24, totalPixels);
                    for (var i = 0; i < samples; i++) {
                        var px = Math.floor(rng() * totalPixels);
                        var idx = px * 4;
                        if (data[idx + 3] === 0) continue;
                        var ch = Math.floor(rng() * 3);
                        var delta = rng() < 0.5 ? -1 : 1;
                        var v = data[idx + ch] + delta;
                        if (v < 0) v = 1;
                        if (v > 255) v = 254;
                        data[idx + ch] = v;
                    }
                }

                function makePerturbedClone(canvas) {
                    var w = canvas.width | 0;
                    var h = canvas.height | 0;
                    if (w <= 0 || h <= 0 || w * h > 4096 * 4096) return null;
                    var clone = document.createElement('canvas');
                    clone.width = w;
                    clone.height = h;
                    var ctx = clone.getContext('2d');
                    if (!ctx) return null;
                    ctx.drawImage(canvas, 0, 0);
                    var img = origGetImageData.call(ctx, 0, 0, w, h);
                    applyCanvasNoise(img, w, h);
                    ctx.putImageData(img, 0, 0);
                    return clone;
                }

                var patchedGetImageData = function getImageData(sx, sy, sw, sh) {
                    var img = origGetImageData.apply(this, arguments);
                    try {
                        applyCanvasNoise(img, sw | 0, sh | 0);
                    } catch (e) {}
                    return img;
                };
                maskNative(patchedGetImageData, 'getImageData');
                CanvasRenderingContext2D.prototype.getImageData = patchedGetImageData;

                var patchedToDataURL = function toDataURL() {
                    try {
                        var clone = makePerturbedClone(this);
                        if (clone) return origToDataURL.apply(clone, arguments);
                    } catch (e) {}
                    return origToDataURL.apply(this, arguments);
                };
                maskNative(patchedToDataURL, 'toDataURL');
                HTMLCanvasElement.prototype.toDataURL = patchedToDataURL;

                if (typeof origToBlob === 'function') {
                    var patchedToBlob = function toBlob() {
                        try {
                            var clone = makePerturbedClone(this);
                            if (clone) return origToBlob.apply(clone, arguments);
                        } catch (e) {}
                        return origToBlob.apply(this, arguments);
                    };
                    maskNative(patchedToBlob, 'toBlob');
                    HTMLCanvasElement.prototype.toBlob = patchedToBlob;
                }
            } catch (e) {}

            // 6. WebGL / WebGL2 GPU parameters & readPixels noise
            try {
                function patchWebGLProto(proto) {
                    if (!proto) return;
                    if (typeof proto.getParameter === 'function') {
                        var origGetParam = proto.getParameter;
                        var patchedGetParam = function getParameter(pname) {
                            if (pname === 0x9245 || pname === 0x1F00) return cfg.webglVendor;
                            if (pname === 0x9246 || pname === 0x1F01) return cfg.webglRenderer;
                            return origGetParam.apply(this, arguments);
                        };
                        maskNative(patchedGetParam, 'getParameter');
                        proto.getParameter = patchedGetParam;
                    }
                    if (typeof proto.readPixels === 'function') {
                        var origReadPixels = proto.readPixels;
                        var patchedReadPixels = function readPixels(x, y, w, h, format, type, pixels) {
                            origReadPixels.apply(this, arguments);
                            try {
                                if (pixels && pixels instanceof Uint8Array && pixels.length >= 4) {
                                    var rng = makeRng((cfg.seed ^ ((w * 2654435761) ^ h)) >>> 0);
                                    var count = Math.min(12, Math.floor(pixels.length / 4));
                                    for (var i = 0; i < count; i++) {
                                        var idx = Math.floor(rng() * (pixels.length / 4)) * 4;
                                        if (pixels[idx + 3] === 0) continue;
                                        var ch = Math.floor(rng() * 3);
                                        pixels[idx + ch] = pixels[idx + ch] ^ 1;
                                    }
                                }
                            } catch (e) {}
                        };
                        maskNative(patchedReadPixels, 'readPixels');
                        proto.readPixels = patchedReadPixels;
                    }
                }
                if (typeof WebGLRenderingContext !== 'undefined') patchWebGLProto(WebGLRenderingContext.prototype);
                if (typeof WebGL2RenderingContext !== 'undefined') patchWebGLProto(WebGL2RenderingContext.prototype);
            } catch (e) {}

            // 7. AudioContext deterministic micro-noise
            try {
                if (typeof AudioBuffer !== 'undefined' && AudioBuffer.prototype.getChannelData) {
                    var origGetChannelData = AudioBuffer.prototype.getChannelData;
                    var touchedBuffers = typeof WeakSet === 'function' ? new WeakSet() : null;
                    var patchedGetChannelData = function getChannelData(channel) {
                        var arr = origGetChannelData.apply(this, arguments);
                        try {
                            if (arr && arr.length && (!touchedBuffers || !touchedBuffers.has(arr))) {
                                if (touchedBuffers) touchedBuffers.add(arr);
                                var rng = makeRng((cfg.seed ^ ((channel + 1) * 1000003) ^ arr.length) >>> 0);
                                var step = Math.max(1, Math.floor(arr.length / 64));
                                for (var i = 0; i < arr.length; i += step) {
                                    arr[i] = arr[i] + ((rng() - 0.5) * 1e-6);
                                }
                            }
                        } catch (e) {}
                        return arr;
                    };
                    maskNative(patchedGetChannelData, 'getChannelData');
                    AudioBuffer.prototype.getChannelData = patchedGetChannelData;
                }
                if (typeof AnalyserNode !== 'undefined' && AnalyserNode.prototype.getFloatFrequencyData) {
                    var origGetFreq = AnalyserNode.prototype.getFloatFrequencyData;
                    var patchedGetFreq = function getFloatFrequencyData(array) {
                        origGetFreq.apply(this, arguments);
                        try {
                            if (array && array.length) {
                                var rng = makeRng((cfg.seed ^ array.length) >>> 0);
                                var step = Math.max(1, Math.floor(array.length / 32));
                                for (var i = 0; i < array.length; i += step) {
                                    if (isFinite(array[i])) {
                                        array[i] = array[i] + ((rng() - 0.5) * 1e-4);
                                    }
                                }
                            }
                        } catch (e) {}
                    };
                    maskNative(patchedGetFreq, 'getFloatFrequencyData');
                    AnalyserNode.prototype.getFloatFrequencyData = patchedGetFreq;
                }
            } catch (e) {}

            // 8. ClientRects sub-pixel perturbation
            try {
                if (typeof Element !== 'undefined' && Element.prototype.getBoundingClientRect && typeof DOMRect === 'function') {
                    var origGetBCR = Element.prototype.getBoundingClientRect;
                    var patchedGetBCR = function getBoundingClientRect() {
                        var r = origGetBCR.apply(this, arguments);
                        if (r && (r.width > 0 || r.height > 0)) {
                            return new DOMRect(r.x, r.y, r.width + cfg.rectNoiseX, r.height + cfg.rectNoiseY);
                        }
                        return r;
                    };
                    maskNative(patchedGetBCR, 'getBoundingClientRect');
                    Element.prototype.getBoundingClientRect = patchedGetBCR;
                }
            } catch (e) {}

            // 9. Timezone override (when explicitly configured)
            try {
                if (cfg.timezone && typeof cfg.tzOffsetMinutes === 'number') {
                    if (typeof Intl !== 'undefined' && Intl.DateTimeFormat && Intl.DateTimeFormat.prototype.resolvedOptions) {
                        var origResolved = Intl.DateTimeFormat.prototype.resolvedOptions;
                        var patchedResolved = function resolvedOptions() {
                            var opts = origResolved.apply(this, arguments);
                            if (opts && typeof opts === 'object') {
                                opts.timeZone = cfg.timezone;
                            }
                            return opts;
                        };
                        maskNative(patchedResolved, 'resolvedOptions');
                        Intl.DateTimeFormat.prototype.resolvedOptions = patchedResolved;
                    }
                    var origGetTZOffset = Date.prototype.getTimezoneOffset;
                    var patchedGetTZOffset = function getTimezoneOffset() {
                        return cfg.tzOffsetMinutes;
                    };
                    maskNative(patchedGetTZOffset, 'getTimezoneOffset');
                    Date.prototype.getTimezoneOffset = patchedGetTZOffset;
                    void origGetTZOffset;
                }
            } catch (e) {}

            // 10. WebRTC IP leak guard (when enabled)
            try {
                if (cfg.blockWebRTC) {
                    var BlockedRTCPeerConnection = function RTCPeerConnection() {
                        this.iceConnectionState = 'closed';
                        this.connectionState = 'closed';
                        this.signalingState = 'closed';
                    };
                    BlockedRTCPeerConnection.prototype.createOffer = function() {
                        return Promise.reject(new Error('WebRTC disabled in incognito fingerprint mode'));
                    };
                    BlockedRTCPeerConnection.prototype.createAnswer = function() {
                        return Promise.reject(new Error('WebRTC disabled in incognito fingerprint mode'));
                    };
                    BlockedRTCPeerConnection.prototype.setLocalDescription = function() { return Promise.resolve(); };
                    BlockedRTCPeerConnection.prototype.setRemoteDescription = function() { return Promise.resolve(); };
                    BlockedRTCPeerConnection.prototype.addIceCandidate = function() { return Promise.resolve(); };
                    BlockedRTCPeerConnection.prototype.createDataChannel = function() { return { close: function() {} }; };
                    BlockedRTCPeerConnection.prototype.close = function() {};
                    maskNative(BlockedRTCPeerConnection, 'RTCPeerConnection');

                    try {
                        Object.defineProperty(window, 'RTCPeerConnection', {
                            value: BlockedRTCPeerConnection,
                            configurable: true,
                            writable: true
                        });
                    } catch (e) {}
                    try {
                        Object.defineProperty(window, 'webkitRTCPeerConnection', {
                            value: BlockedRTCPeerConnection,
                            configurable: true,
                            writable: true
                        });
                    } catch (e) {}
                }
            } catch (e) {}
        })();
        """
    }
}
