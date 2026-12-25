import AVFoundation
import Foundation
import SwiftData

/// 后台并发安全的 SwiftData 读写 Actor。
/// 所有方法均仅接受/返回 `Sendable` 基础类型或 Snapshot 值类型，
/// 杜绝跨线程访问 `@Model` 实例导致的数据竞争或崩溃。
@ModelActor
actor RecordingStoreActor {
    // MARK: - 录音切片 CRUD

    func insertSegment(
        id: UUID,
        startDate: Date,
        fileName: String,
        sampleRate: Int,
        bitRate: Int,
        syncStatus: SyncStatus = .localOnly
    ) throws -> SegmentSnapshot {
        let model = RecordingSegment(
            id: id,
            startDate: startDate,
            endDate: startDate,
            fileName: fileName,
            duration: 0,
            fileSize: 0,
            syncStatus: syncStatus,
            segmentType: .recording,
            sampleRate: sampleRate,
            bitRate: bitRate
        )
        modelContext.insert(model)
        try modelContext.save()
        return model.snapshot()
    }

    func finalizeSegment(
        id: UUID,
        endDate: Date,
        duration: TimeInterval,
        fileSize: Int64,
        syncStatus: SyncStatus,
        note: String? = nil
    ) throws -> SegmentSnapshot? {
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return nil }
        model.endDate = max(model.startDate, endDate)
        model.duration = max(0, duration)
        model.fileSize = max(0, fileSize)
        model.syncStatus = syncStatus
        if let note {
            model.note = note
        }
        try modelContext.save()
        return model.snapshot()
    }

    func insertGapSegment(startDate: Date, endDate: Date, reason: String) throws -> SegmentSnapshot {
        let clampedEnd = max(startDate, endDate)
        let model = RecordingSegment(
            id: UUID(),
            startDate: startDate,
            endDate: clampedEnd,
            fileName: "",
            duration: clampedEnd.timeIntervalSince(startDate),
            fileSize: 0,
            syncStatus: .localOnly,
            segmentType: .interruptionGap,
            sampleRate: 0,
            bitRate: 0,
            note: reason
        )
        modelContext.insert(model)
        try modelContext.save()
        return model.snapshot()
    }

    func updateSyncStatus(id: UUID, status: SyncStatus) throws {
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return }
        model.syncStatus = status
        try modelContext.save()
    }

    func updateMusicRegions(id: UUID, regions: [MusicRegion]) throws {
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return }
        model.musicRegions = regions
        try modelContext.save()
    }

    func deleteSegment(id: UUID) throws {
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.id == id }
        )
        if let model = try modelContext.fetch(descriptor).first {
            let fileName = model.fileName
            if !fileName.isEmpty {
                try? FileManager.default.removeItem(at: StoragePaths.recordingURL(for: fileName))
                try? FileManager.default.removeItem(at: StoragePaths.waveformCacheURL(for: model.id))
            }
            modelContext.delete(model)
            try modelContext.save()
            EKLog.info(.storage, "已删除切片记录", meta: "id=\(id.uuidString.prefix(8)), file=\(fileName)")
        }
    }

    func fetchSegments(forDay day: Date) throws -> [SegmentSnapshot] {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: day)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else {
            return []
        }
        return try fetchSegments(overlapping: startOfDay, end: endOfDay)
    }

    func fetchSegments(overlapping start: Date, end: Date) throws -> [SegmentSnapshot] {
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.endDate >= start && $0.startDate <= end },
            sortBy: [SortDescriptor(\.startDate, order: .forward)]
        )
        return try modelContext.fetch(descriptor).map { $0.snapshot() }
    }

    /// 返回所有存在有效录音（或当前正在录制中切片）的日期集合，供日历小圆点标记使用。
    func fetchRecordedDays(activeSegmentID: UUID?) throws -> Set<RecordedDayKey> {
        let recordingRaw = SegmentType.recording.rawValue
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.segmentTypeRaw == recordingRaw }
        )
        let models = try modelContext.fetch(descriptor)
        let calendar = Calendar.current
        var days = Set<RecordedDayKey>()

        for model in models {
            guard model.duration > 0 || model.id == activeSegmentID else { continue }
            let startDay = calendar.startOfDay(for: model.startDate)
            days.insert(RecordedDayKey(date: startDay, calendar: calendar))

            // 兼容跨午夜切片：同时标记跨越的日期（单片最多标记 3 天以防异常时间戳）
            let endDay = calendar.startOfDay(for: model.endDate)
            if endDay > startDay {
                var cursor = startDay
                for _ in 0..<2 {
                    guard let next = calendar.date(byAdding: .day, value: 1, to: cursor),
                          next <= endDay else { break }
                    days.insert(RecordedDayKey(date: next, calendar: calendar))
                    cursor = next
                }
            }
        }
        return days
    }

    func fetchTodayRecordedDuration(activeSegmentID: UUID? = nil) throws -> TimeInterval {
        let segments = try fetchSegments(forDay: Date())
        return segments
            .filter { $0.segmentType == .recording && $0.id != activeSegmentID }
            .reduce(0) { $0 + $1.duration }
    }

    func fetchPendingSyncSegments(activeSegmentID: UUID?) throws -> [SegmentSnapshot] {
        let pendingRaw = SyncStatus.pendingUpload.rawValue
        let failedRaw = SyncStatus.failed.rawValue
        let recordingRaw = SegmentType.recording.rawValue
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate {
                $0.segmentTypeRaw == recordingRaw &&
                ($0.syncStatusRaw == pendingRaw || $0.syncStatusRaw == failedRaw)
            },
            sortBy: [SortDescriptor(\.startDate, order: .forward)]
        )
        return try modelContext.fetch(descriptor)
            .filter { $0.id != activeSegmentID && $0.duration > 0 }
            .map { $0.snapshot() }
    }

    func fetchPendingSyncCount(activeSegmentID: UUID?) throws -> Int {
        try fetchPendingSyncSegments(activeSegmentID: activeSegmentID).count
    }

    func fetchPurgeableSyncedSegments(olderThanDays days: Int) throws -> [SegmentSnapshot] {
        guard days > 0 else { return [] }
        let cutoff = Date().addingTimeInterval(-TimeInterval(days * 86400))
        let syncedRaw = SyncStatus.synced.rawValue
        let recordingRaw = SegmentType.recording.rawValue
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate {
                $0.segmentTypeRaw == recordingRaw &&
                $0.syncStatusRaw == syncedRaw &&
                $0.endDate < cutoff
            },
            sortBy: [SortDescriptor(\.startDate, order: .forward)]
        )
        return try modelContext.fetch(descriptor).map { $0.snapshot() }
    }

    /// 修复因系统强杀/崩溃而未能正确封存的切片（`duration == 0` 且非当前录制切片）。
    func repairOrphanedSegments(excluding activeSegmentID: UUID?, isCloudAvailable: Bool) async throws -> Int {
        let recordingRaw = SegmentType.recording.rawValue
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.segmentTypeRaw == recordingRaw && $0.duration == 0 }
        )
        let orphans = try modelContext.fetch(descriptor).filter { $0.id != activeSegmentID }
        var repaired = 0
        var removed = 0
        for model in orphans {
            let url = StoragePaths.recordingURL(for: model.fileName)
            let size = StoragePaths.fileSizeBytes(at: url)
            if size > 0 {
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let modified = (attrs?[.modificationDate] as? Date) ?? model.startDate
                let asset = AVURLAsset(url: url)
                let measured = (try? await asset.load(.duration).seconds) ?? 0
                let fallbackDuration = max(0, modified.timeIntervalSince(model.startDate))
                let finalDuration = (measured.isFinite && measured > 0.1) ? measured : fallbackDuration
                model.endDate = max(model.startDate, model.startDate.addingTimeInterval(finalDuration))
                model.duration = finalDuration
                model.fileSize = size
                model.syncStatus = isCloudAvailable ? .pendingUpload : .localOnly
                if model.note.isEmpty {
                    model.note = "已自动修复异常退出切片"
                }
                repaired += 1
                EKLog.warning(.storage, "自动修复未封存切片", meta: "file=\(model.fileName), dur=\(String(format: "%.1f", finalDuration))s, size=\(size)")
            } else {
                EKLog.warning(.storage, "清理空文件残留切片", meta: "file=\(model.fileName)")
                modelContext.delete(model)
                removed += 1
            }
        }
        if !orphans.isEmpty {
            try modelContext.save()
            EKLog.info(.storage, "孤儿切片检查完成", meta: "repaired=\(repaired), removed=\(removed)")
        }
        return repaired
    }

    /// 修复因上次进程被系统回收/崩溃而停留在“等待恢复”状态的中断记录。
    func repairStaleInterruptions() throws -> Int {
        let descriptor = FetchDescriptor<InterruptionEvent>(
            predicate: #Predicate { $0.recoveredAt == nil }
        )
        let stale = try modelContext.fetch(descriptor)
        guard !stale.isEmpty else { return 0 }
        for event in stale {
            event.recoveredAt = event.beganAt
            event.missedDuration = 0
            event.recoverySource = "上次会话异常终止"
            event.wasSuccessful = false
        }
        try modelContext.save()
        EKLog.warning(.recovery, "已标记未闭环历史中断记录", meta: "count=\(stale.count)")
        return stale.count
    }

    /// 将无 iCloud 权限时历史遗留的 `pendingUpload` 重置为 `localOnly`（避免无意义计数）。
    func downgradePendingToLocalOnly() throws {
        let pendingRaw = SyncStatus.pendingUpload.rawValue
        let failedRaw = SyncStatus.failed.rawValue
        let descriptor = FetchDescriptor<RecordingSegment>(
            predicate: #Predicate { $0.syncStatusRaw == pendingRaw || $0.syncStatusRaw == failedRaw }
        )
        let items = try modelContext.fetch(descriptor)
        guard !items.isEmpty else { return }
        for item in items {
            item.syncStatus = .localOnly
        }
        try modelContext.save()
        EKLog.info(.sync, "无 iCloud 权限，已将待同步切片降级为仅本地", meta: "count=\(items.count)")
    }

    // MARK: - 书签 CRUD

    func insertBookmark(timestamp: Date = Date(), label: String, segmentID: UUID?) throws -> BookmarkSnapshot {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = RecordingBookmark(
            id: UUID(),
            timestamp: timestamp,
            label: cleanLabel.isEmpty ? "重点标记" : cleanLabel,
            segmentID: segmentID
        )
        modelContext.insert(model)
        try modelContext.save()
        return model.snapshot()
    }

    func fetchBookmarks(forDay day: Date) throws -> [BookmarkSnapshot] {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: day)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else {
            return []
        }
        let descriptor = FetchDescriptor<RecordingBookmark>(
            predicate: #Predicate { $0.timestamp >= startOfDay && $0.timestamp < endOfDay },
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )
        return try modelContext.fetch(descriptor).map { $0.snapshot() }
    }

    func fetchBookmarks(overlapping start: Date, end: Date) throws -> [BookmarkSnapshot] {
        let descriptor = FetchDescriptor<RecordingBookmark>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp <= end },
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )
        return try modelContext.fetch(descriptor).map { $0.snapshot() }
    }

    func updateBookmark(id: UUID, newLabel: String) throws {
        let cleanLabel = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let descriptor = FetchDescriptor<RecordingBookmark>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return }
        model.label = cleanLabel.isEmpty ? "重点标记" : cleanLabel
        try modelContext.save()
        EKLog.info(.storage, "更新书签备注", meta: "id=\(id.uuidString.prefix(8))")
    }

    func deleteBookmark(id: UUID) throws {
        let descriptor = FetchDescriptor<RecordingBookmark>(
            predicate: #Predicate { $0.id == id }
        )
        if let model = try modelContext.fetch(descriptor).first {
            modelContext.delete(model)
            try modelContext.save()
            EKLog.info(.storage, "删除书签", meta: "id=\(id.uuidString.prefix(8))")
        }
    }

    // MARK: - 中断日志 CRUD

    func fetchRecentInterruptions(limit: Int = 30) throws -> [InterruptionSnapshot] {
        var descriptor = FetchDescriptor<InterruptionEvent>(
            sortBy: [SortDescriptor(\.beganAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return try modelContext.fetch(descriptor).map { $0.snapshot() }
    }

    func insertInterruptionStart(id: UUID, beganAt: Date, reason: String) throws -> InterruptionSnapshot {
        let model = InterruptionEvent(
            id: id,
            beganAt: beganAt,
            recoveredAt: nil,
            missedDuration: 0,
            reason: reason,
            recoverySource: "等待恢复",
            retryAttempts: 0,
            wasSuccessful: false
        )
        modelContext.insert(model)
        try modelContext.save()
        return model.snapshot()
    }

    func updateInterruptionProgress(id: UUID, attempts: Int, recoverySource: String) throws {
        let descriptor = FetchDescriptor<InterruptionEvent>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return }
        model.retryAttempts = attempts
        model.recoverySource = recoverySource
        try modelContext.save()
    }

    func completeInterruption(
        id: UUID,
        recoveredAt: Date,
        recoverySource: String,
        retryAttempts: Int,
        wasSuccessful: Bool
    ) throws -> InterruptionSnapshot? {
        let descriptor = FetchDescriptor<InterruptionEvent>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return nil }
        model.recoveredAt = recoveredAt
        model.missedDuration = max(0, recoveredAt.timeIntervalSince(model.beganAt))
        model.recoverySource = recoverySource
        model.retryAttempts = retryAttempts
        model.wasSuccessful = wasSuccessful
        try modelContext.save()
        return model.snapshot()
    }

    func clearInterruptionLogs() throws {
        let descriptor = FetchDescriptor<InterruptionEvent>()
        let all = try modelContext.fetch(descriptor)
        for event in all {
            modelContext.delete(event)
        }
        try modelContext.save()
    }

    // MARK: - 导出记录 CRUD

    func insertExportedItem(
        id: UUID = UUID(),
        title: String,
        fileName: String,
        format: ExportFormat,
        fileSize: Int64,
        sourceStartDate: Date,
        sourceEndDate: Date,
        duration: TimeInterval,
        enhancedSpeech: Bool,
        destination: ExportDestination
    ) throws -> ExportedItemSnapshot {
        let model = ExportedItem(
            id: id,
            createdAt: Date(),
            title: title,
            fileName: fileName,
            format: format,
            fileSize: fileSize,
            sourceStartDate: sourceStartDate,
            sourceEndDate: sourceEndDate,
            duration: duration,
            enhancedSpeech: enhancedSpeech,
            destination: destination
        )
        modelContext.insert(model)
        try modelContext.save()
        return model.snapshot()
    }

    func renameExportedItem(id: UUID, newTitle: String) throws {
        let clean = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let descriptor = FetchDescriptor<ExportedItem>(
            predicate: #Predicate { $0.id == id }
        )
        guard let model = try modelContext.fetch(descriptor).first else { return }
        model.title = clean
        try modelContext.save()
    }

    func deleteExportedItem(id: UUID) throws {
        let descriptor = FetchDescriptor<ExportedItem>(
            predicate: #Predicate { $0.id == id }
        )
        if let model = try modelContext.fetch(descriptor).first {
            try? FileManager.default.removeItem(at: model.fileURL)
            modelContext.delete(model)
            try modelContext.save()
        }
    }
}
