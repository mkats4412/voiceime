import Foundation
import AVFoundation
import CoreGraphics

/// 録音中の音量判定ステータス（ユーザー設定しきい値 audioThresholdDB と 1:1 連動）
public enum AudioVolumeStatus: Equatable {
    case idle        // 無音・待機中 (< -52 dB かつしきい値未満)
    case tooQuiet    // 小声 (-52 dB 以上だがしきい値未満)
    case sufficient  // 十分な音量 (しきい値以上かつ < -3 dB)
    case clipping    // 大音量・音割れ付近 (>= -3 dB)
}

/// ウェーブフォームの 1 バー分のサンプルデータ
public struct WaveformSample: Equatable {
    public let level: CGFloat
    public let status: AudioVolumeStatus

    public init(level: CGFloat, status: AudioVolumeStatus) {
        self.level = level
        self.status = status
    }

    public static let silent = WaveformSample(level: 0.0, status: .idle)
}

/// 録音中のリアルタイム音量レベルとウェーブフォーム履歴を管理する専用モデル。
/// FloatingPreviewController とは分離し、LiveWaveformView のみを約 28fps で軽量更新する。
@MainActor
public final class AudioWaveformMonitor: ObservableObject {
    public static let shared = AudioWaveformMonitor()

    nonisolated public static let barCount: Int = 20
    nonisolated public static let minFloorDB: Float = -60.0
    nonisolated public static let quietSpeechFloorDB: Float = -52.0
    nonisolated public static let clippingThresholdDB: Float = -3.0
    nonisolated public static let sufficientHoldSeconds: TimeInterval = 0.40

    @Published public private(set) var samples: [WaveformSample]
    @Published public private(set) var currentStatus: AudioVolumeStatus = .idle
    @Published public private(set) var currentLevelDB: Float = -60.0

    private var lastSufficientTimestamp: TimeInterval = 0.0

    public init() {
        self.samples = Array(repeating: .silent, count: Self.barCount)
    }

    /// 録音開始・一時停止・停止時に波形とステータスをリセット
    public func reset() {
        samples = Array(repeating: .silent, count: Self.barCount)
        currentStatus = .idle
        currentLevelDB = Self.minFloorDB
        lastSufficientTimestamp = 0.0
    }

    /// 新しい音量サンプルを末尾に追加し、ステータスを更新
    public func appendLevel(
        avgDB: Float,
        peakDB: Float,
        thresholdDB: Float,
        now: TimeInterval = CFAbsoluteTimeGetCurrent()
    ) {
        let rawStatus = Self.classifyStatus(avgDB: avgDB, peakDB: peakDB, thresholdDB: thresholdDB)
        let normalized = Self.normalizedLevel(fromDB: avgDB)

        var updated = samples
        if updated.count >= Self.barCount {
            updated.removeFirst(updated.count - Self.barCount + 1)
        }
        updated.append(WaveformSample(level: normalized, status: rawStatus))
        samples = updated
        currentLevelDB = avgDB

        // 発話中の音節間でステータス表示が激しくチラつかないよう、十分な音量を 0.40 秒間ホールド
        switch rawStatus {
        case .clipping:
            lastSufficientTimestamp = now
            currentStatus = .clipping
        case .sufficient:
            lastSufficientTimestamp = now
            currentStatus = .sufficient
        case .tooQuiet, .idle:
            if lastSufficientTimestamp > 0.0 && (now - lastSufficientTimestamp) < Self.sufficientHoldSeconds {
                currentStatus = .sufficient
            } else {
                currentStatus = rawStatus
            }
        }
    }

    // MARK: - Pure Calculation Helpers (Nonisolated / Thread-Safe)

    /// AVAudioPCMBuffer から RMS 平均 dB と Peak dB を軽量計算する（オーディオレンダースレッドから安全に呼び出し可能）
    nonisolated public static func calculateLevels(from buffer: AVAudioPCMBuffer) -> (avgDB: Float, peakDB: Float) {
        guard let channelData = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
            return (minFloorDB, minFloorDB)
        }

        let len = Int(buffer.frameLength)
        var sum: Float = 0.0
        var peak: Float = 0.0

        for i in 0..<len {
            let sample = channelData[i]
            let absVal = abs(sample)
            if absVal > peak { peak = absVal }
            sum += sample * sample
        }

        let rms = sqrt(sum / Float(len))
        let avgDB: Float = (rms > 0.00001) ? max(minFloorDB, min(0.0, 20.0 * log10(rms))) : minFloorDB
        let peakDB: Float = (peak > 0.00001) ? max(minFloorDB, min(0.0, 20.0 * log10(peak))) : minFloorDB
        return (avgDB, peakDB)
    }

    /// dB 値 (-60dB ... 0dB) を視覚的なバー高さ (0.0 ... 1.0) に正規化する
    nonisolated public static func normalizedLevel(fromDB db: Float) -> CGFloat {
        let clamped = max(minFloorDB, min(0.0, db))
        let linear = Double((clamped - minFloorDB) / (0.0 - minFloorDB))
        // 通常の発話帯域 (-40dB〜-10dB) が見やすく動くよう緩やかなカーブを適用
        return CGFloat(pow(linear, 1.35))
    }

    /// ユーザー設定しきい値 (thresholdDB) と 1:1 で連動した音量ステータス判定
    nonisolated public static func classifyStatus(
        avgDB: Float,
        peakDB: Float,
        thresholdDB: Float
    ) -> AudioVolumeStatus {
        if peakDB >= clippingThresholdDB {
            return .clipping
        }
        if avgDB >= thresholdDB {
            return .sufficient
        }
        if avgDB >= quietSpeechFloorDB {
            return .tooQuiet
        }
        return .idle
    }
}
