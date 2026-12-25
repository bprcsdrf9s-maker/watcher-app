def sub(p,*pairs):
    s=open(p).read()
    for a,b in pairs: assert s.count(a)==1,(p,a,s.count(a)); s=s.replace(a,b)
    open(p,'w').write(s)
sub('Matinee/App/MatineeApp.swift',('.onAppear { PlayerPresenter.shared.model = model }','.onAppear { PlayerPresenter.shared.model = model; HdrProbe.start() }'))
sub('Matinee/Player/MPVPlayerViewController.swift',('(view.window?.screen ?? UIScreen.main).potentialEDRHeadroom > 1','HdrProbe.hdr'))
sub('Matinee/Player/MPVPlayer.swift',
('        mpv = h\n\n        layer.framebufferOnly','        mpv = h\n        mpv_request_log_messages(h, "v")\n\n        layer.framebufferOnly'),
('        case MPV_EVENT_HOOK:\n','''        case MPV_EVENT_LOG_MESSAGE:
            if let m = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee {
                let t = String(cString: m.prefix) + ": " + String(cString: m.text).trimmingCharacters(in: .newlines)
                let l = t.lowercased()
                if ["surface","colorspace","color space","swapchain","hwdec","videotoolbox","dolby","ao/","ao:","audiounit","channel","[e]","error","warn","fail","(+)","vf:","tone","hdr","hook"].contains(where: l.contains) { HdrProbe.log("   " + t) }
            }
        case MPV_EVENT_HOOK:
'''),
('    private func keepTracks(_ h: OpaquePointer) {','''    func probeState() -> String {
        guard let h = mpv else { return "gone" }
        return ["aid", "audio-codec-name", "audio-params/channel-count", "audio-out-params/channel-count", "current-ao", "hwdec-current", "video-params/gamma", "video-params/colormatrix",
                "video-out-params/gamma", "video-target-params/gamma", "video-target-params/primaries", "video-target-params/max-luma", "target-colorspace-hint", "vf",
                "estimated-vf-fps", "frame-drop-count", "decoder-frame-drop-count"].map { "\\($0)=\\(getString(h, $0) ?? "-")" }.joined(separator: " ")
    }

    private func keepTracks(_ h: OpaquePointer) {'''))
s=open('project.yml').read(); a='    sources:\n      - path: Matinee\n'; assert s.count(a)==1
open('project.yml','w').write(s.replace(a,a+'      - path: HdrProbe/HdrProbe.swift\n'))

# The simulator's graphics driver crashes when mpv reads a frame back (for the Picture in Picture still): a gray one there.
import os
if os.environ.get('PROBE_GRAY') == '1':
    sub('Matinee/Player/MPVPlayer.swift', ('    private func snapshot(_ h: OpaquePointer) -> CVPixelBuffer? {\n', """    private func snapshot(_ h: OpaquePointer) -> CVPixelBuffer? {
        do {
            guard let b = pipBuffer(width: 1280, height: 720) else { return nil }
            CVPixelBufferLockBaseAddress(b, []); memset(CVPixelBufferGetBaseAddress(b), 0x80, CVPixelBufferGetDataSize(b)); CVPixelBufferUnlockBaseAddress(b, [])
            return b
        }
"""))

sub('Matinee/Player/MPVPlayer.swift', ('opticalOutputScale: 10_000)', 'opticalOutputScale: Float(HdrProbe.env["PROBE_SCALE"] ?? "10000")!)'),
    ('            layer.edrMetadata = on ? range : nil\n', '            layer.edrMetadata = on ? range : nil\n            HdrProbe.log("SHOWHDR \\(on) peaks \\(peaks)")\n'))
