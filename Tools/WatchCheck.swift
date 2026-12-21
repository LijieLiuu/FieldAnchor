import AppKit
import WebKit

// From the checkout root on macOS with VP9 support:
// xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library Tools/WatchCheck.swift -o /tmp/watch-check
// /tmp/watch-check             # Check controls, chapters and duration recovery
// /tmp/watch-check --sample    # One uninterrupted two-minute Mac playback
@main @MainActor
private enum WatchCheck {
    static func main() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.isEmpty || arguments == ["--sample"] else {
            FileHandle.standardError.write(Data("Usage: watch-check [--sample]\n".utf8))
            exit(64)
        }
        let sample = !arguments.isEmpty
        DispatchQueue.global().asyncAfter(deadline: .now() + (sample ? 180 : 90)) {
            FileHandle.standardError.write(Data("Watch check timed out\n".utf8))
            exit(1)
        }
        do {
            let media = URL(fileURLWithPath: "BoxFieldLab/Docs/Media", isDirectory: true).standardizedFileURL
            for mode in sample ? ["sample"] : ["chapters", "zero", "fallback"] {
                try await run(media, mode: mode)
            }
        } catch {
            FileHandle.standardError.write(Data("Watch check failed: \(error as NSError)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ media: URL, mode: String) async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        if mode == "fallback" {
            config.userContentController.addUserScript(WKUserScript(
                source: "Object.defineProperty(HTMLMediaElement.prototype, 'addTextTrack', {value: undefined})",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        } else if mode == "zero" {
            config.userContentController.addUserScript(WKUserScript(source: """
                const proto = HTMLMediaElement.prototype;
                const original = Object.getOwnPropertyDescriptor(proto, 'duration');
                Object.defineProperty(proto, 'duration', { configurable: true, get: () => 0 });
                window.restoreDuration = () => Object.defineProperty(proto, 'duration', original);
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        // Detached WKWebViews can defer video loading indefinitely.
        let host = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        host.ignoresMouseEvents = true
        host.contentView = web
        host.setFrameOrigin(NSPoint(x: -18_000, y: -18_000))
        host.orderBack(nil)
        defer { host.close() }
        let page = media.appendingPathComponent("Watch.html")
        for url in [page, media.appendingPathComponent("Frame-43.html"),
                    media.appendingPathComponent("Trace-Inspector.html")] {
            guard try url.checkResourceIsReachable() else { throw CocoaError(.fileNoSuchFile) }
        }
        web.loadFileURL(page, allowingReadAccessTo: media)
        while web.url == nil || web.isLoading { try await Task.sleep(for: .milliseconds(25)) }
        let result = try await web.callAsyncJavaScript(exercise, arguments: ["mode": mode], contentWorld: .page)
        if mode == "sample", let csv = result as? String {
            print(csv)
            return
        }
        guard result as? Bool == true else { throw CocoaError(.fileReadCorruptFile) }
        print("PASS Watch.html, \(mode)")
    }

    private static let exercise = #"""
    const byID = name => document.getElementById(name);
    const assert = (ok, message) => { if (!ok) throw new Error(message); };
    const video = byID('film'), buttons = [...document.querySelectorAll('button[data-seconds]')];
    function settled(v, level = 2, allowZero = false) {
        return new Promise((resolve, reject) => {
            const events = ['durationchange', 'loadedmetadata', 'loadeddata', 'canplay', 'seeked', 'error'];
            function check() {
                if (!v.error && (v.seeking || v.readyState < level || (!allowZero && !(Number.isFinite(v.duration) && v.duration > 0)))) return;
                events.forEach(name => v.removeEventListener(name, check));
                if (v.error) reject(new Error(v.src + ': ' + v.error.message));
                else resolve();
            }
            events.forEach(name => v.addEventListener(name, check));
            check();
        });
    }
    await settled(video, 2, mode === 'zero');
    if (mode === 'zero') {
        assert(video.duration === 0 && byID('hold').disabled && !video.textTracks.length, 'zero duration');
        window.restoreDuration();
        for (let i = 0; i < 2; i++) video.dispatchEvent(new Event('durationchange'));
    }
    assert(!byID('hold').disabled, 'hold unavailable');
    // Zero-based first picture of each scene in this edit. The cover belongs
    // to the first scene. Each VP9 block PTS is rounded to the nearest ms.
    const cuts = [0,151,361,541,691,901,1081,1231,1381,1561,1741,1891,2101,2251,2401,2611,2851,3031,3241,3421];
    const pts = i => Math.round(i * 1000 / 30) / 1000;
    assert(buttons.length === cuts.length && video.duration === pts(3601) && !byID('controls').hidden, 'film');
    assert(video.textTracks.length === (mode === "fallback" ? 0 : 1), 'track count');
    const track = video.textTracks[0];
    if (track) {
        assert(track.kind === 'chapters' && track.mode === 'hidden' && track.cues.length === cuts.length, 'track');
        cuts.forEach((f, i) => {
            const cue = track.cues[i];
            assert(cue.startTime === pts(f) && cue.endTime === pts(cuts[i+1] ?? 3601)
                && cue.text === buttons[i].lastChild.textContent, 'cue ' + i);
        });
    }
    function scene(i) {
        const button = buttons[i];
        assert(button.getAttribute('aria-current') === 'step' && buttons.filter(b => b.hasAttribute('aria-current')).length === 1
            && byID('now').textContent === button.textContent
            && byID('description').textContent === button.nextElementSibling.textContent
            && byID('previous').disabled === (i === 0) && byID('next').disabled === (i === cuts.length-1),
            'scene ' + i + ' at ' + video.currentTime);
    }

    // Record offsets in the media clock. DOM delivery need not coincide
    // with compositing or with any particular physical refresh.
    if (mode === 'sample') {
        const seen = [], events = [];
        const observer = new MutationObserver(() => {
            const index = buttons.findIndex(b => b.hasAttribute('aria-current'));
            seen.push([index, video.currentTime]);
        });
        observer.observe(byID('now'), {childList:true, subtree:true});
        video.addEventListener('timeupdate', () => events.push(video.currentTime));
        const done = new Promise((resolve, reject) => {
            video.addEventListener('ended', resolve, {once:true});
            video.addEventListener('error', () => reject(new Error('playback')), {once:true});
        });
        await video.play();
        await done;
        observer.disconnect();
        scene(cuts.length-1);
        assert(seen.length === cuts.length-1, 'missed or extra scene changes');
        const rows = ['chapter,cut_ms,timeupdate_offset_ms,label_offset_ms'];
        const offset = (t,start) => ((t - start)*1000).toFixed(6);
        seen.forEach(([index,time],i) => {
            const start = pts(cuts[i+1]);
            const event = events.find(t => t >= start);
            assert(index === i+1 && event !== undefined, 'missing event or out of order');
            const end = pts(cuts[i+2] ?? 3601);
            assert(start <= time && time < end && event < end,
                'clock crossed chapter ' + index + ' before observation: label ' + time + ', timeupdate ' + event);
            rows.push([index, Math.round(start*1000), offset(event,start), offset(time,start)].join(','));
        });
        return rows.join('\n');
    }

    // Synchronous probes exercise the shipped listeners without 3,601 seeks.
    let time = 0;
    Object.defineProperty(video, 'currentTime', {configurable: true, get: () => time, set: t => { time = t; }});
    try {
        for (let i = 0, frame = 0; frame < 3601; frame++) {
            if (frame === cuts[i+1]) i++;
            time = pts(frame);
            video.dispatchEvent(new Event('timeupdate'));
            scene(i);
        }
        for (let i = cuts.length-1; i > 0; i--) {
            time = pts(cuts[i]) - .000001;
            video.dispatchEvent(new Event('seeking'));
            scene(i-1);
            time = pts(cuts[i]);
            (track ?? video).dispatchEvent(new Event(track ? 'cuechange' : 'seeked'));
            scene(i);
        }
        // A scene cut can precede its clock event. Exercise each transport
        // action before the new label arrives, keeping actual playback stopped.
        Object.defineProperty(video, 'play', {configurable:true, value: async () => {}});
        for (let i = 2; i < cuts.length-1; i++) {
            for (const [action, target, frame] of [
                ['previous', i-1, cuts[i-1]], ['replay', i, cuts[i]],
                ['next', i+1, cuts[i+1]], ['hold', i, cuts[i+1]-1]
            ]) {
                time = pts(cuts[i]) - .000001;
                video.dispatchEvent(new Event('timeupdate'));
                scene(i-1);
                time = pts(cuts[i]);
                byID(action).click();
                assert(pts(frame) <= time && time < pts(frame+1), action + ' before notification ' + i);
                scene(target);
            }
        }
    } finally {
        delete video.play;
        delete video.currentTime;
        video.dispatchEvent(new Event('timeupdate'));
    }

    // Native WebKit seeks. Test packet membership, not a wall-clock deadline.
    async function jump(control, i) {
        control.click();
        video.pause();
        await settled(video);
        const first = cuts[i] || 1;
        assert(pts(first) <= video.currentTime && video.currentTime < pts(first+1), 'jump ' + i);
        scene(i);
    }
    for (let i = cuts.length-1; i >= 0; i--) {
        await jump(buttons[i], i);
        byID('hold').click();
        await settled(video);
        const next = cuts[i+1] ?? 3601;
        assert(video.paused && pts(next-1) <= video.currentTime && video.currentTime < pts(next), 'hold ' + i);
        scene(i);
    }
    await jump(byID('next'), 1);
    await jump(byID('replay'), 1);
    await jump(byID('previous'), 0);
    const tickLink = document.querySelector('a[href="Frame-43.html"]');
    assert(tickLink && tickLink.textContent.includes('One tick'), 'offline comparison link');
    const traceLink = document.querySelector('a[href="Trace-Inspector.html"]');
    assert(traceLink && traceLink.textContent.includes('Trace inspector'), 'offline replay link');
    // Each short film has a one-frame poster followed by 30 frames per second.
    for (const [name, correct, seconds] of [['challenge', 0, 24], ['motion', 1, 60]]) {
        const end = 1 + seconds * 30;
        const dialog = byID(name), trigger = byID('open-' + name), clip = dialog.querySelector('video');
        const answers = [...dialog.querySelectorAll('[data-answer]')], out = dialog.querySelector('output');
        const invitation = out.textContent, details = dialog.querySelector('details');
        async function close() {
            const closed = new Promise(resolve => dialog.addEventListener('close', resolve, {once:true}));
            dialog.querySelector('form button').click();
            await closed;
            assert(!dialog.open && clip.paused && video.paused && video.currentTime === held, name + ' close');
            assert(document.activeElement === trigger, name + ' return focus');
        }
        const held = video.currentTime;
        trigger.focus();
        trigger.click();
        await settled(clip, 1);
        assert(!trigger.hidden && dialog.open && clip.duration === pts(end) && answers.length === 2, name);
        assert(dialog.contains(document.activeElement), name + ' modal focus');
        const question = dialog.querySelector('.answers').getAttribute('aria-labelledby');
        assert(dialog.contains(byID(question)) && !details.contains(byID(question)) &&
            clip.getAttribute('aria-describedby') === question, name + ' describes the question before the answer');
        assert(!details.open && details.textContent.includes(name === 'motion' ? '−0.039 mm' : 'Frame 49'),
            name + ' answer is in the optional transcript');
        if (name === 'motion') {
            assert(['87,000', '87,001', '966.667 ms', 'picture 44 twice'].every(s => details.textContent.includes(s)),
                'motion transcript includes the request times and both observed outcomes');
        }
        for (const pick of [1-correct, correct]) {
            answers[pick].click();
            assert(out.textContent === answers[pick].dataset.answer && out.textContent.startsWith('Correct') === (pick === correct)
                && answers.every((b, i) => b.getAttribute('aria-pressed') === String(i === pick)), name + ' answer');
        }
        details.open = true;
        clip.currentTime = 1;
        await settled(clip);
        clip.play().catch(() => {});
        await close();
        trigger.click();
        await settled(clip);
        assert(dialog.open && clip.currentTime === 0 && !details.open && out.textContent === invitation
            && answers.every(b => b.getAttribute('aria-pressed') === 'false'), name + ' reset');
        await close();
        scene(0);
    }
    return true;
    """#
}
