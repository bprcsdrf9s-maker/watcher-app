import SwiftUI

/// Test only: the app's player laid out as its own screen does it, with a subtitle on.
struct SubHost: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SubTest { SubTest() }
    func updateUIViewController(_ vc: SubTest, context: Context) {}
}

final class SubTest: UIViewController {
    let player = MPVPlayer()
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds, side = max(b.width, b.height), scale = UIScreen.main.scale
        view.backgroundColor = .black
        if player.layer.superlayer == nil { view.layer.addSublayer(player.layer) }
        player.layer.frame = CGRect(x: (b.width - side) / 2, y: (b.height - side) / 2, width: side, height: side)
        player.layer.contentsScale = scale
        player.layer.drawableSize = CGSize(width: side * scale, height: side * scale)
        player.setVisibleMargins(x: Double((side - b.width) / 2 / side), y: Double((side - b.height) / 2 / side))
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        var o = MPVPlayer.Options()
        o.autoSubtitles = true
        player.start(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["FILM"]!), headers: [:], startAt: 0, options: o)
    }
}
