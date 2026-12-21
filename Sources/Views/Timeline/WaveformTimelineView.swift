import SwiftUI

/// 可缩放、可双滑块拖拽选区的全天波形时间轴组件。
struct WaveformTimelineView: View {
    let dayStart: Date
    let dayEnd: Date
    let segments: [SegmentSnapshot]
    let peaksBySegment: [UUID: [Float]]
    let bookmarks: [BookmarkSnapshot]
    @Binding var selectionStart: Date
    @Binding var selectionEnd: Date
    @Binding var zoomScale: CGFloat

    @State private var dragBaseStart: Date?
    @State private var dragBaseEnd: Date?

    private var totalDaySeconds: TimeInterval {
        max(1, dayEnd.timeIntervalSince(dayStart))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("波形时间轴（拖拽绿色把手选段）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 10) {
                    Button {
                        zoomScale = max(1, zoomScale / 1.5)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    Text("\(String(format: "%.1fx", zoomScale))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        zoomScale = min(12, zoomScale * 1.5)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                }
                .font(.caption)
            }

            GeometryReader { outerProxy in
                let contentWidth = max(outerProxy.size.width, outerProxy.size.width * zoomScale)
                let height = outerProxy.size.height

                ScrollView(.horizontal, showsIndicators: true) {
                    ZStack(alignment: .topLeading) {
                        // 底层 Canvas：小时刻度、录音块、波形、中断空窗、音乐标记、书签
                        Canvas { context, size in
                            drawTimeline(context: context, size: size)
                        }
                        .frame(width: contentWidth, height: height)

                        // 半透明选区高亮框
                        let startX = xPosition(for: selectionStart, width: contentWidth)
                        let endX = xPosition(for: selectionEnd, width: contentWidth)
                        let clampedStart = min(startX, endX)
                        let clampedWidth = max(6, abs(endX - startX))

                        Rectangle()
                            .fill(Color("AccentColor").opacity(0.16))
                            .overlay(
                                Rectangle()
                                    .stroke(Color("AccentColor").opacity(0.85), lineWidth: 1.5)
                            )
                            .frame(width: clampedWidth, height: height - 22)
                            .offset(x: clampedStart, y: 0)
                            .allowsHitTesting(false)

                        // 起始拖拽把手
                        trimHandle(isStart: true, height: height - 22)
                            .offset(x: startX - 14, y: 0)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        if dragBaseStart == nil { dragBaseStart = selectionStart }
                                        guard let base = dragBaseStart else { return }
                                        let deltaSeconds = (Double(value.translation.width) / Double(contentWidth)) * totalDaySeconds
                                        let proposed = base.addingTimeInterval(deltaSeconds)
                                        selectionStart = min(max(dayStart, proposed), selectionEnd.addingTimeInterval(-1))
                                    }
                                    .onEnded { _ in
                                        dragBaseStart = nil
                                    }
                            )

                        // 结束拖拽把手
                        trimHandle(isStart: false, height: height - 22)
                            .offset(x: endX - 14, y: 0)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        if dragBaseEnd == nil { dragBaseEnd = selectionEnd }
                                        guard let base = dragBaseEnd else { return }
                                        let deltaSeconds = (Double(value.translation.width) / Double(contentWidth)) * totalDaySeconds
                                        let proposed = base.addingTimeInterval(deltaSeconds)
                                        selectionEnd = max(min(dayEnd, proposed), selectionStart.addingTimeInterval(1))
                                    }
                                    .onEnded { _ in
                                        dragBaseEnd = nil
                                    }
                            )
                    }
                    .frame(width: contentWidth, height: height)
                }
            }
            .frame(height: 156)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.tertiarySystemGroupedBackground))
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            // 图例说明
            HStack(spacing: 14) {
                legendDot(color: Color("AccentColor"), label: "录音")
                legendDot(color: .orange, label: "中断空窗")
                legendDot(color: .purple, label: "音乐区间")
                legendDot(color: .yellow, label: "书签")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func trimHandle(isStart: Bool, height: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
                .frame(width: 28, height: height)
            Rectangle()
                .fill(Color("AccentColor"))
                .frame(width: 3, height: height)
            Circle()
                .fill(Color("AccentColor"))
                .frame(width: 14, height: 14)
                .offset(y: isStart ? -height * 0.34 : height * 0.34)
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
        }
    }

    private func xPosition(for date: Date, width: CGFloat) -> CGFloat {
        let ratio = date.timeIntervalSince(dayStart) / totalDaySeconds
        return CGFloat(min(1, max(0, ratio))) * width
    }

    private func drawTimeline(context: GraphicsContext, size: CGSize) {
        let plotHeight = size.height - 22
        let midY = plotHeight / 2

        // 背景水平参考线
        var centerLine = Path()
        centerLine.move(to: CGPoint(x: 0, y: midY))
        centerLine.addLine(to: CGPoint(x: size.width, y: midY))
        context.stroke(centerLine, with: .color(.gray.opacity(0.25)), lineWidth: 0.75)

        // 小时刻度（缩放放大后自动更密集）
        let hourStep = zoomScale >= 6 ? 1 : (zoomScale >= 2.5 ? 2 : 4)
        for hour in stride(from: 0, through: 24, by: hourStep) {
            let x = CGFloat(Double(hour) / 24.0) * size.width
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: 0))
            tick.addLine(to: CGPoint(x: x, y: plotHeight))
            context.stroke(tick, with: .color(.gray.opacity(0.15)), lineWidth: 0.6)

            let label = String(format: "%02d:00", hour)
            let resolved = context.resolve(Text(label).font(.system(size: 9)).foregroundColor(.secondary))
            let textX = min(size.width - 28, max(2, x - 12))
            context.draw(resolved, at: CGPoint(x: textX, y: size.height - 10), anchor: .leading)
        }

        // 绘制所有切片与中断空窗
        for segment in segments {
            let segStartX = xPosition(for: segment.startDate, width: size.width)
            let segEndX = xPosition(for: segment.endDate, width: size.width)
            let segWidth = max(2, segEndX - segStartX)
            let segRect = CGRect(x: segStartX, y: 6, width: segWidth, height: plotHeight - 12)

            if segment.segmentType == .interruptionGap {
                context.fill(Path(segRect), with: .color(.orange.opacity(0.32)))
                context.stroke(Path(segRect), with: .color(.orange.opacity(0.7)), lineWidth: 1)
                continue
            }

            // 正常录音底色块
            context.fill(Path(roundedRect: segRect, cornerRadius: 3), with: .color(Color("AccentColor").opacity(0.12)))

            // 音乐标记区间（紫红色背景）
            for music in segment.musicRegions {
                let mStart = segment.startDate.addingTimeInterval(music.startOffset)
                let mEnd = segment.startDate.addingTimeInterval(music.endOffset)
                let mx = xPosition(for: mStart, width: size.width)
                let mEndX = xPosition(for: mEnd, width: size.width)
                let mRect = CGRect(x: mx, y: 6, width: max(2, mEndX - mx), height: plotHeight - 12)
                context.fill(Path(mRect), with: .color(.purple.opacity(0.28)))
            }

            // 波形柱体
            if let peaks = peaksBySegment[segment.id], !peaks.isEmpty {
                let maxBarCount = max(1, Int(segWidth / 2))
                let step = max(1, peaks.count / maxBarCount)
                var wavePath = Path()
                var idx = 0
                while idx < peaks.count {
                    let ratio = Double(idx) / Double(max(1, peaks.count - 1))
                    let bx = segStartX + CGFloat(ratio) * segWidth
                    let amp = max(0.06, CGFloat(peaks[idx])) * (plotHeight * 0.38)
                    wavePath.move(to: CGPoint(x: bx, y: midY - amp))
                    wavePath.addLine(to: CGPoint(x: bx, y: midY + amp))
                    idx += step
                }
                context.stroke(wavePath, with: .color(Color("AccentColor").opacity(0.88)), lineWidth: 1.2)
            } else {
                // 尚无波形缓存时先显示连续胶囊条
                let fallbackRect = CGRect(x: segStartX, y: midY - 6, width: segWidth, height: 12)
                context.fill(Path(roundedRect: fallbackRect, cornerRadius: 3), with: .color(Color("AccentColor").opacity(0.5)))
            }
        }

        // 绘制书签标记线
        for bm in bookmarks {
            let bx = xPosition(for: bm.timestamp, width: size.width)
            var pin = Path()
            pin.move(to: CGPoint(x: bx, y: 0))
            pin.addLine(to: CGPoint(x: bx, y: plotHeight))
            context.stroke(pin, with: .color(.yellow.opacity(0.95)), lineWidth: 1.5)
            let dot = CGRect(x: bx - 3, y: 1, width: 6, height: 6)
            context.fill(Path(ellipseIn: dot), with: .color(.yellow))
        }
    }
}
