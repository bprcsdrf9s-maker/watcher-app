import Foundation
import Accelerate
import Libavformat
import Libavcodec
import Libavutil
import Libswresample

// Skip Intro timed to the exact file that's playing, like Netflix and Plex do it: by recognising
// the show's theme music.
//
// While an episode plays, the detector keeps saving the next stretch of what the player has
// already downloaded (no extra network), decodes just its audio and turns it into a compact
// fingerprint. The first time two episodes of a show are seen, the stretch of audio they share
// in their first minutes is the intro: that becomes the show's theme. From then on the theme is
// looked for in every episode, which gives its intro's start and end in that exact release.

// MARK: - Fingerprints

/// Philips-style audio fingerprint: one 32-bit hash per ~0.1 s of mono audio at 5512 Hz.
/// The same recording gives hashes that differ in few bits; unrelated audio differs in about half.
enum AudioFingerprint {
    static let sampleRate = 5512
    static let hop = 551                                     // samples per hash
    static let frameSize = 2048                              // 0.37 s analysis window
    static let seconds = Double(hop) / Double(sampleRate)    // ≈0.1 s per hash

    private static let bandEdges: [Int] = {
        // 33 log-spaced bands between 300 Hz and 2 kHz, as FFT bin indices.
        (0...33).map { b in
            let f = 300 * pow(2000.0 / 300.0, Double(b) / 33)
            return Int(f * Double(frameSize) / Double(sampleRate))
        }
    }()

    /// Hash i describes the audio starting at sample i * hop. Hash 0 is a placeholder (0).
    static func hashes(_ samples: [Float]) -> [UInt32] {
        guard samples.count >= frameSize else { return [] }
        let log2n = vDSP_Length(11)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }

        let half = frameSize / 2
        var window = [Float](repeating: 0, count: frameSize)
        vDSP_hann_window(&window, vDSP_Length(frameSize), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0, count: frameSize)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        var energy = [Float](repeating: 0, count: 33)
        var previous = [Float](repeating: 0, count: 33)
        var out: [UInt32] = []
        out.reserveCapacity(samples.count / hop + 1)

        samples.withUnsafeBufferPointer { source in
            var start = 0
            while start + frameSize <= samples.count {
                vDSP_vmul(source.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(frameSize))
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        windowed.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                    }
                }
                for b in 0..<33 {
                    var sum: Float = 0
                    var k = bandEdges[b]
                    let end = max(bandEdges[b] + 1, bandEdges[b + 1])
                    while k < end { sum += power[k]; k += 1 }
                    energy[b] = sum
                }
                if start == 0 {
                    out.append(0)
                } else {
                    var hash: UInt32 = 0
                    for m in 0..<32 where (energy[m] - energy[m + 1]) - (previous[m] - previous[m + 1]) > 0 {
                        hash |= 1 << UInt32(m)
                    }
                    out.append(hash)
                }
                swap(&energy, &previous)
                start += hop
            }
        }
        return out
    }
}

// MARK: - Matching

enum FingerprintMatch {
    /// Bit error rate of `b` against `a[shift...]`, skipping placeholder/silent hashes.
    static func ber(_ a: [UInt32], _ b: [UInt32], shift: Int, count: Int) -> (ber: Double, used: Int) {
        var errors = 0, used = 0
        var i = 0
        while i < count {
            let x = a[shift + i], y = b[i]
            if x != 0 && y != 0 { errors += (x ^ y).nonzeroBitCount; used += 1 }
            i += 1
        }
        return (used > 0 ? Double(errors) / Double(used * 32) : 1, used)
    }

    /// Where the theme starts in the episode (hash index), if it's there.
    static func findTheme(_ theme: [UInt32], in episode: [UInt32]) -> Int? {
        let need = min(theme.count, 100)                 // at least 10 s of the theme must be in view
        guard episode.count >= need else { return nil }
        var best: (offset: Int, ber: Double)?
        for offset in 0...(episode.count - need) {
            let n = min(theme.count, episode.count - offset)
            // Quick reject on the first 4 s: unrelated audio sits around 0.5.
            let head = ber(episode, theme, shift: offset, count: min(n, 40))
            if head.used >= 20 && head.ber > 0.4 { continue }
            let full = ber(episode, theme, shift: offset, count: n)
            guard full.used >= need / 2, full.ber < 0.3 else { continue }
            if best == nil || full.ber < best!.ber { best = (offset, full.ber) }
        }
        return best?.offset
    }

    /// The longest stretch (15 s to 2.5 min) of identical audio in two episodes' openings.
    /// Returns where it starts in each (hash indices) and its length in hashes.
    static func commonSegment(_ a: [UInt32], _ b: [UInt32]) -> (aStart: Int, bStart: Int, length: Int)? {
        // Vote for time shifts using exact matches of each hash's two 16-bit halves.
        var index: [UInt32: [Int]] = [:]
        for (i, h) in a.enumerated() where h != 0 {
            index[h & 0xFFFF, default: []].append(i)
            index[(h >> 16) | 0x1_0000, default: []].append(i)
        }
        var votes: [Int: Int] = [:]
        for (j, h) in b.enumerated() where h != 0 {
            for key in [h & 0xFFFF, (h >> 16) | 0x1_0000] {
                guard let list = index[key], list.count <= 12 else { continue }
                for i in list { votes[j - i, default: 0] += 1 }
            }
        }
        // Neighbouring shifts belong to the same alignment (hashes are ~0.1 s apart).
        let candidates = votes.filter { $0.value >= 6 }.sorted { $0.value > $1.value }.prefix(8).map(\.key)

        var best: (aStart: Int, bStart: Int, length: Int)?
        for shift in candidates {                          // b index = a index + shift
            let lo = max(0, -shift), hi = min(a.count, b.count - shift)
            guard hi - lo > 150 else { continue }
            var errors = [Int](repeating: 16, count: hi - lo)
            var silent = [Bool](repeating: true, count: hi - lo)
            for i in lo..<hi {
                let x = a[i], y = b[i + shift]
                if x != 0 && y != 0 { errors[i - lo] = (x ^ y).nonzeroBitCount; silent[i - lo] = false }
            }
            // Longest run where a 2 s moving average of bit errors stays low.
            let w = 20
            guard errors.count > w else { continue }
            var sum = errors[0..<w].reduce(0, +)
            var runStart = -1
            var bestRun = (start: 0, length: 0)
            for k in 0...(errors.count - w) {
                if k > 0 { sum += errors[k + w - 1] - errors[k - 1] }
                if Double(sum) / Double(32 * w) < 0.3 {
                    if runStart < 0 { runStart = k }
                    let length = k + w - runStart
                    if length > bestRun.length { bestRun = (runStart, length) }
                } else {
                    runStart = -1
                }
            }
            // The 2 s window blurs the edges; trim edge hashes that don't really match.
            while bestRun.length > 0, errors[bestRun.start] > 10 { bestRun.start += 1; bestRun.length -= 1 }
            while bestRun.length > 0, errors[bestRun.start + bestRun.length - 1] > 10 { bestRun.length -= 1 }
            guard bestRun.length >= 150, bestRun.length <= 1500 else { continue }
            // Shared silence or a shared studio logo isn't an intro: needs real audio throughout.
            let audible = silent[bestRun.start..<(bestRun.start + bestRun.length)].filter { !$0 }.count
            guard Double(audible) / Double(bestRun.length) > 0.8 else { continue }
            let aStart = lo + bestRun.start
            if best == nil || bestRun.length > best!.length {
                best = (aStart, aStart + shift, bestRun.length)
            }
        }
        return best
    }
}

// MARK: - Decoding audio (FFmpeg)

enum AudioDecoder {
    /// The file's main audio track as mono floats at 5512 Hz, and where it starts in the file (s).
    static func decode(path: String, maxSeconds: Double) -> (samples: [Float], start: Double)? {
        var format: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&format, path, nil, nil) == 0, let fmt = format else { return nil }
        defer { avformat_close_input(&format) }
        guard avformat_find_stream_info(fmt, nil) >= 0 else { return nil }

        var codec: UnsafePointer<AVCodec>?
        let streamIndex = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, -1, &codec, 0)
        guard streamIndex >= 0, let codec, let stream = fmt.pointee.streams[Int(streamIndex)] else { return nil }

        var context = avcodec_alloc_context3(codec)
        guard let ctx = context else { return nil }
        defer { avcodec_free_context(&context) }
        guard avcodec_parameters_to_context(ctx, stream.pointee.codecpar) >= 0 else { return nil }
        ctx.pointee.pkt_timebase = stream.pointee.time_base
        guard avcodec_open2(ctx, codec, nil) >= 0 else { return nil }

        var outLayout = AVChannelLayout()
        av_channel_layout_default(&outLayout, 1)
        defer { av_channel_layout_uninit(&outLayout) }
        var resampler: OpaquePointer?
        // Freed on every way out, including when it was made but couldn't start.
        defer { swr_free(&resampler) }
        guard swr_alloc_set_opts2(&resampler, &outLayout, AV_SAMPLE_FMT_FLT, Int32(AudioFingerprint.sampleRate),
                                  &ctx.pointee.ch_layout, ctx.pointee.sample_fmt, ctx.pointee.sample_rate, 0, nil) >= 0,
              let swr = resampler, swr_init(swr) >= 0 else { return nil }

        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer { av_packet_free(&packet); av_frame_free(&frame) }
        guard let pkt = packet, let frm = frame else { return nil }

        let maxSamples = Int(maxSeconds * Double(AudioFingerprint.sampleRate))
        var samples: [Float] = []
        samples.reserveCapacity(min(maxSamples, 2_000_000))
        var start: Double?
        var buffer = [Float](repeating: 0, count: 8192)
        let timeBase = stream.pointee.time_base

        func drain() {
            while avcodec_receive_frame(ctx, frm) >= 0 {
                if start == nil, frm.pointee.pts != Int64.min, timeBase.den != 0 {
                    start = Double(frm.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)
                }
                let inCount = frm.pointee.nb_samples
                let capacity = Int(swr_get_out_samples(swr, inCount)) + 64
                if buffer.count < capacity { buffer = [Float](repeating: 0, count: capacity) }
                let produced: Int32 = buffer.withUnsafeMutableBytes { raw in
                    var outPlane: UnsafeMutablePointer<UInt8>? = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    return withUnsafePointer(to: &outPlane) { outPlanes in
                        let inPlanes = UnsafeRawPointer(frm.pointee.extended_data)
                            .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                        return swr_convert(swr, outPlanes, Int32(capacity), inPlanes, inCount)
                    }
                }
                if produced > 0 { samples.append(contentsOf: buffer[0..<Int(produced)]) }
                av_frame_unref(frm)
            }
        }

        while samples.count < maxSamples, av_read_frame(fmt, pkt) >= 0 {
            if pkt.pointee.stream_index == streamIndex, avcodec_send_packet(ctx, pkt) >= 0 { drain() }
            av_packet_unref(pkt)
        }
        _ = avcodec_send_packet(ctx, nil)
        drain()
        guard !samples.isEmpty else { return nil }
        return (samples, start ?? 0)
    }
}

// MARK: - Saved themes

enum IntroPrints {
    struct Show: Codable {
        var theme: [UInt32]?
        var refs: [String: [UInt32]] = [:]   // episode id -> fingerprint of its first minutes
        var order: [String] = []
    }

    private static var folder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("IntroPrints", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func url(_ show: String) -> URL {
        let safe = show.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return folder.appendingPathComponent(String(safe) + ".json")
    }

    static func load(_ show: String) -> Show {
        guard let data = try? Data(contentsOf: url(show)),
              let saved = try? JSONDecoder().decode(Show.self, from: data) else { return Show() }
        return saved
    }

    static func save(_ show: String, _ value: Show) {
        if let data = try? JSONEncoder().encode(value) { try? data.write(to: url(show), options: .atomic) }
    }
}

// MARK: - Detector

/// Runs alongside one episode in the mpv player and reports its intro once it's sure.
final class IntroDetector {
    private weak var player: MPVPlayer?
    private let show: String
    private let videoId: String
    private let onFound: (SkipSegment) -> Void
    private let queue = DispatchQueue(label: "watcher.intro-detector", qos: .utility)
    private let window: Double = 15 * 60          // intros are in the first 15 minutes
    private var timer: Timer?
    private var stepQueued = false                // main thread

    // Detector queue only:
    private var hashes: [UInt32] = []             // hash i = audio at i * AudioFingerprint.seconds into the episode
    private var prints: IntroPrints.Show
    private var failures = 0
    private var finished = false
    private var found = false

    /// Needs the episode from its first second, so it only runs when playback starts at the beginning.
    init?(player: MPVPlayer, show: String, videoId: String, startAt: Double, onFound: @escaping (SkipSegment) -> Void) {
        guard startAt < 5 else { return nil }
        self.player = player
        self.show = show
        self.videoId = videoId
        self.onFound = onFound
        self.prints = IntroPrints.load(show)
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.schedule() }
    }

    /// Player closing: stop, and keep this episode's opening for comparing with the next one.
    func stop() {
        timer?.invalidate()
        timer = nil
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            remember()
        }
    }

    private func schedule() {
        guard !stepQueued else { return }
        stepQueued = true
        queue.async { [weak self] in
            self?.step()
            DispatchQueue.main.async { self?.stepQueued = false }
        }
    }

    private func step() {
        guard !finished, let player, player.started else { return }
        let covered = Double(hashes.count) * AudioFingerprint.seconds
        if covered >= window || failures >= 3 {
            finished = true
            remember()
            DispatchQueue.main.async { self.timer?.invalidate() }
            return
        }
        guard let cacheEnd = player.cachedUntil() else { return }
        // Slices overlap by 5 s so each new one can be lined up with what's already analysed.
        let overlap = 5.0
        let from = hashes.isEmpty ? 0 : max(0, covered - overlap)
        // About 48 MB of the stream per temp file, but never under 20 s: high-bitrate 4K
        // (60+ Mbps) would otherwise get slices too short to ever add anything new, and stall.
        let bytesPerSecond = max(player.fileBytesPerSecond() ?? 1_000_000, 100_000)
        let length = min(90, max(20, 48_000_000 / bytesPerSecond))
        let to = min(cacheEnd - 1, from + length, window)
        // Wait for more to download: at least 8 s past the overlap.
        guard to - from >= (hashes.isEmpty ? 10 : overlap + 8) else { return }

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("intro-\(UUID().uuidString).mkv").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard player.dumpCache(from: from, to: to, path: path),
              let audio = AudioDecoder.decode(path: path, maxSeconds: to - from + 30) else {
            failures += 1
            return
        }
        let slice = AudioFingerprint.hashes(audio.samples)
        guard slice.count > 50 else { failures += 1; return }

        if hashes.isEmpty {
            // The first slice starts at the very beginning of the file.
            let lead = max(0, Int((audio.start / AudioFingerprint.seconds).rounded()))
            hashes = [UInt32](repeating: 0, count: lead) + slice
        } else {
            guard let at = align(slice, near: from) else { failures += 1; return }
            let newFrom = hashes.count - at
            if newFrom >= 0 && newFrom < slice.count { hashes += slice[newFrom...] }
        }
        failures = 0
        detect()
    }

    /// Where a new slice's first hash sits in the episode. mpv saves slices with their own
    /// timestamps starting at 0 and from the keyframe before the asked-for time, so this is found
    /// by matching the slice's audio against the 5 s it shares with what's already analysed.
    private func align(_ slice: [UInt32], near from: Double) -> Int? {
        let expected = Int(from / AudioFingerprint.seconds)
        let lowest = max(0, expected - 200)                       // up to 20 s earlier (keyframe)
        let highest = min(hashes.count - 30, expected + 10)
        guard lowest <= highest else { return nil }
        var best: (shift: Int, ber: Double)?
        for shift in lowest...highest {
            let overlap = min(slice.count, hashes.count - shift)
            guard overlap >= 30 else { continue }
            let r = FingerprintMatch.ber(hashes, slice, shift: shift, count: overlap)
            guard r.used >= 20 else { continue }
            if best == nil || r.ber < best!.ber { best = (shift, r.ber) }
        }
        guard let best, best.ber < 0.25 else { return nil }
        return best.shift
    }

    private func detect() {
        guard !found else { return }
        let covered = Double(hashes.count) * AudioFingerprint.seconds
        if let theme = prints.theme, theme.count >= 100,
           let start = FingerprintMatch.findTheme(theme, in: hashes) {
            report(start: start, length: theme.count)
            return
        }
        // No saved theme yet, or this season's theme is new: compare with earlier episodes.
        guard prints.theme == nil || covered >= 300 else { return }
        for id in prints.order.reversed() where id != videoId {
            guard let reference = prints.refs[id],
                  let match = FingerprintMatch.commonSegment(reference, hashes) else { continue }
            // Only once the shared stretch has visibly ended in this episode's downloaded audio.
            guard match.bStart + match.length < hashes.count - 50 else { continue }
            prints.theme = Array(hashes[match.bStart..<(match.bStart + match.length)])
            IntroPrints.save(show, prints)
            report(start: match.bStart, length: match.length)
            return
        }
    }

    private func report(start: Int, length: Int) {
        found = true
        let segment = SkipSegment(kind: .intro,
                                  start: Double(start) * AudioFingerprint.seconds,
                                  end: Double(start + length) * AudioFingerprint.seconds)
        DispatchQueue.main.async { self.onFound(segment) }
    }

    /// Saves this episode's opening (if enough was analysed) for comparing with later episodes.
    private func remember() {
        guard hashes.count >= 1800, prints.refs[videoId] == nil else { return }
        prints.refs[videoId] = Array(hashes.prefix(9000))
        prints.order.append(videoId)
        while prints.order.count > 3 {
            let old = prints.order.removeFirst()
            prints.refs[old] = nil
        }
        IntroPrints.save(show, prints)
    }
}
