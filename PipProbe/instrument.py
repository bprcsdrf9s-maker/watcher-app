# Test branch only: adds logging to the players and a way to open a test video. Never merged.
import re,sys
def sub(p,f):
    s=open(p).read(); t=f(s); assert s!=t,p; open(p,'w').write(t)
names=r'(?:pictureInPicture\w+|didEnterBackground|willEnterForeground|didBecomeActive|willResignActive|finish|close|cleanup|playNext|openMoreLikeThis|end|startPictureInPictureRendering|stopPictureInPictureRendering|setVideoEnabled|play|pause)'
def logs(s):
    s=re.sub(r'(\n[^\n]*\bfunc '+names+r'\([^{]*\{)\n(?!\s*player\?\.paused)', r'\1\n        PipProbe.log(#function)\n', s)
    return s.replace('private lazy var pip','lazy var pip').replace('private var pip:','var pip:')
sub('Matinee/Player/MPVPlayerViewController.swift', lambda s: logs(s)
    .replace('private func enqueue(_ buffer: CVPixelBuffer) {','private func enqueue(_ buffer: CVPixelBuffer) {\n        PipProbe.frame(buffer)')
    .replace('if let attachments = CMSampleBufferGetSampleAttachmentsArray','if PipProbe.variant != "timed", let attachments = CMSampleBufferGetSampleAttachmentsArray')
    .replace('        renderer.enqueue(sample)','        if PipProbe.variant == "layer" { displayLayer.enqueue(sample) } else { renderer.enqueue(sample) }')
    .replace('        CMTimebaseSetTime(timebase, time','        if !["timed", "steady"].contains(PipProbe.variant) { CMTimebaseSetTime(timebase, time').replace('player.position), preferredTimescale: 600))','player.position), preferredTimescale: 600)) }')
    .replace('        pip?.displayLayer.frame = bounds','        pip?.displayLayer.frame = PipProbe.variant == "fit" ? AVMakeRect(aspectRatio: CGSize(width: 16, height: 9), insideRect: bounds) : bounds')
    .replace('videoView.layer.insertSublayer(pip.displayLayer, below: player.layer)','if PipProbe.variant == "top" { videoView.layer.addSublayer(pip.displayLayer) } else { videoView.layer.insertSublayer(pip.displayLayer, below: player.layer) }')
    .replace('failedToStartPictureInPictureWithError error: Error) {','failedToStartPictureInPictureWithError error: Error) {\n        PipProbe.log("ERROR \\(error)")')
    .replace('private var controller: AVPictureInPictureController?','var controller: AVPictureInPictureController?'))
# No account in the test: let the next episode through.
sub('Matinee/Player/PlayerPresenter.swift', lambda s: logs(s).replace('''private func belongsHere(_ request: PlaybackRequest) -> Bool {
''','''private func belongsHere(_ request: PlaybackRequest) -> Bool {
        if PipProbe.on { return true }
'''))
# The simulator's graphics driver crashes when mpv reads a frame back: a gray one instead, there only.
def gray(s):
    a='    private func snapshot(_ h: OpaquePointer) -> CVPixelBuffer? {\n'; assert s.count(a)==1
    r='                _ = mpv_render_context_render(ctx, &params)'; assert s.count(r)==1
    s=s.replace(r,'                let rc = mpv_render_context_render(ctx, &params)\n                if PipProbe.frames % 60 == 19 { PipProbe.log("RENDER \\(rc)") }')
    return logs(s).replace(a, a+'''        do {
            guard let b = pipBuffer(width: 1280, height: 720) else { return nil }
            CVPixelBufferLockBaseAddress(b, []); memset(CVPixelBufferGetBaseAddress(b), 0x80, CVPixelBufferGetDataSize(b)); CVPixelBufferUnlockBaseAddress(b, [])
            return b
        }
''')
sub('Matinee/Player/MPVPlayer.swift', gray)
sub('Matinee/App/MatineeApp.swift', lambda s: s.replace('.onAppear { PlayerPresenter.shared.model = model }','.onAppear { PlayerPresenter.shared.model = model; PipProbe.start() }'))
