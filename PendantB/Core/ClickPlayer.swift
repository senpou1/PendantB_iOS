import Foundation
import AVFoundation
import UIKit

/// 按键音（AVAudioPlayer，音量固定 0.5）与轻触震动
final class ClickPlayer {

    private var player: AVAudioPlayer?
    private var lastPlay = Date.distantPast

    init() {
        guard let url = Bundle.main.url(forResource: "click", withExtension: "wav") else { return }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.volume = 0.5
        player?.prepareToPlay()
    }

    func play() {
        guard let p = player else { return }
        let now = Date()
        if now.timeIntervalSince(lastPlay) < 0.05 { return }
        lastPlay = now
        p.currentTime = 0
        p.play()
    }

    func vibrate() {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.prepare()
        g.impactOccurred()
    }
}
