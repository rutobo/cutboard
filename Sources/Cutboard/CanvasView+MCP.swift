import AppKit
import AVFoundation
import UniformTypeIdentifiers

// MARK: - MCP API

extension CanvasView {
    func doubleArg(_ args: [String: Any], _ key: String) -> Double? {
        guard let raw = args[key] else { return nil }
        if let n = raw as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let i = raw as? Int { return Double(i) }
        return nil
    }

    private func boolArg(_ args: [String: Any], _ key: String) -> Bool? {
        guard let raw = args[key] else { return nil }
        if let n = raw as? NSNumber {
            guard CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue
        }
        return raw as? Bool
    }

    private static let skipBeforeSnapshotTools: Set<String> = [
        "open_project",
        "save_project",
        "get_state",
        "get_transcript",
        "search_transcript",
        "list_markers",
        "list_whisper_models",
        "get_selection_context",
        "validate_timeline",
        "render_contact_sheet",
        "render_timeline_sheet",
        "inspect_cuts",
        "analyze_audio",
        "detect_scenes",
        "export_timeline",
        "export_fcpxml",
        "zoom_to_fit",
        "focus_items",
        "toggle_transcript_panel",
    ]

    func handleMCPTool(name: String, args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let beforeSnap: Snapshot? = Self.skipBeforeSnapshotTools.contains(name) ? nil : snapshot()
        beginMCPActivity(tool: name)

        let result = await dispatchMCPTool(name: name, args: args)

        var touchedIDs = Set<UUID>()
        if let beforeSnap {
            let beforeByID = Dictionary(uniqueKeysWithValues: beforeSnap.items.map { ($0.id, $0) })
            let afterItems = snapshot().items
            for st in afterItems {
                if let prev = beforeByID[st.id] {
                    if prev != st {
                        touchedIDs.insert(st.id)
                    }
                } else {
                    touchedIDs.insert(st.id)
                }
            }
        }
        endMCPActivity(tool: name, touchedIDs: touchedIDs)
        return result
    }

    private func dispatchMCPTool(name: String, args: [String: Any]) async -> Result<[String: Any], MCPError> {
        if activeTransaction != nil && name != "commit_transaction" && name != "rollback_transaction" {
            resetTransactionTimeout()
        }

        switch name {
        case "get_state":
            return .success(mcpState())

        case "place_clip":
            return mcpPlaceClip(args)

        case "assemble_timeline":
            return await mcpAssembleTimeline(args)

        case "ripple_delete":
            return mcpRippleDelete(args)

        case "close_gaps":
            return mcpCloseGaps(args)

        case "begin_transaction":
            guard activeTransaction == nil else {
                return .failure(.init(message: "A transaction is already active. Commit or roll it back before starting a new one."))
            }
            guard isIdle else {
                return .failure(.init(message: "Canvas is busy (interactive drag in progress)."))
            }
            let rawName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let txName = (rawName?.isEmpty == false) ? rawName! : "AI Edit"
            let rawTimeout = doubleArg(args, "timeout_seconds") ?? 120.0
            let timeout = min(max(rawTimeout, 5.0), 3600.0)
            let tx = UndoTransaction(
                id: UUID(),
                name: txName,
                initialSnapshot: snapshot(),
                opCount: 0,
                timeoutSeconds: timeout,
                timeoutTask: nil
            )
            activeTransaction = tx
            resetTransactionTimeout()
            return .success([
                "transaction_id": tx.id.uuidString,
                "name": txName,
                "timeout_seconds": timeout,
            ])

        case "commit_transaction":
            guard let tx = activeTransaction else {
                return .failure(.init(message: "No active transaction to commit."))
            }
            tx.timeoutTask?.cancel()
            activeTransaction = nil
            let rawName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalName = (rawName?.isEmpty == false) ? rawName! : tx.name
            let changed = tx.initialSnapshot != snapshot()
            if changed {
                pushUndoSnapshot(tx.initialSnapshot, name: finalName)
            }
            return .success([
                "committed": true,
                "transaction_id": tx.id.uuidString,
                "action_name": finalName,
                "changed": changed,
                "operations_recorded": tx.opCount,
            ])

        case "rollback_transaction":
            guard let tx = activeTransaction else {
                return .failure(.init(message: "No active transaction to roll back."))
            }
            tx.timeoutTask?.cancel()
            activeTransaction = nil
            applySnapshot(tx.initialSnapshot)
            return .success([
                "rolled_back": true,
                "transaction_id": tx.id.uuidString,
            ])

        case "batch":
            guard let ops = args["operations"] as? [[String: Any]], !ops.isEmpty else {
                return .failure(.init(message: "Parameter 'operations' must be a non-empty array of tool call objects."))
            }
            let forbidden: Set<String> = [
                "batch", "begin_transaction", "commit_transaction", "rollback_transaction",
                "undo", "redo", "open_project",
            ]
            var validated: [(tool: String, arguments: [String: Any])] = []
            validated.reserveCapacity(ops.count)
            for (idx, op) in ops.enumerated() {
                guard let tool = op["tool"] as? String, !tool.isEmpty else {
                    return .failure(.init(message: "Batch operation at index \(idx) is missing a valid 'tool' string."))
                }
                if forbidden.contains(tool) {
                    return .failure(.init(message: "Tool '\(tool)' is not allowed inside batch operations."))
                }
                let stepArgs: [String: Any]
                if let rawArgs = op["arguments"], !(rawArgs is NSNull) {
                    guard let dict = rawArgs as? [String: Any] else {
                        return .failure(.init(message: "Batch operation at index \(idx) ('\(tool)') has non-object 'arguments'."))
                    }
                    stepArgs = dict
                } else {
                    stepArgs = [:]
                }
                validated.append((tool: tool, arguments: stepArgs))
            }

            let rawName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let actionName = (rawName?.isEmpty == false) ? rawName! : "AI Edit"
            let atomic = args["atomic"] as? Bool ?? true

            let savepoint = snapshot()
            suppressUndoDepth += 1
            defer { suppressUndoDepth -= 1 }

            var results: [[String: Any]] = []
            results.reserveCapacity(validated.count)
            for (i, step) in validated.enumerated() {
                if Task.isCancelled {
                    if atomic {
                        applySnapshot(savepoint)
                    } else if savepoint != snapshot() {
                        if activeTransaction == nil {
                            pushUndoSnapshot(savepoint, name: actionName)
                        } else {
                            activeTransaction?.opCount += 1
                        }
                    }
                    return .failure(.init(message: "Batch cancelled."))
                }
                let res = await dispatchMCPTool(name: step.tool, args: step.arguments)
                switch res {
                case .success(let data):
                    results.append([
                        "index": i,
                        "tool": step.tool,
                        "ok": true,
                        "data": data,
                    ])
                case .failure(let err):
                    if atomic {
                        applySnapshot(savepoint)
                        return .failure(.init(message: "Batch failed at index \(i) ('\(step.tool)'): \(err.message). Rolled back."))
                    } else {
                        let changed = savepoint != snapshot()
                        if activeTransaction == nil {
                            if changed {
                                pushUndoSnapshot(savepoint, name: actionName)
                            }
                        } else {
                            activeTransaction?.opCount += 1
                        }
                        return .success([
                            "action_name": actionName,
                            "completed_count": results.count,
                            "failed_at_index": i,
                            "error": err.message,
                            "changed": changed,
                            "results": results,
                        ])
                    }
                }
            }

            let changed = savepoint != snapshot()
            if activeTransaction == nil {
                if changed {
                    pushUndoSnapshot(savepoint, name: actionName)
                }
            } else {
                activeTransaction?.opCount += 1
            }
            return .success([
                "action_name": actionName,
                "completed_count": results.count,
                "changed": changed,
                "results": results,
            ])

        case "save_project":
            let targetURL: URL
            if let rawPath = args["path"] as? String,
               !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var u = URL(fileURLWithPath: rawPath)
                if u.pathExtension.isEmpty {
                    u = u.appendingPathExtension("cutboard")
                }
                targetURL = u
            } else if let existing = currentProjectURL {
                targetURL = existing
            } else {
                return .failure(.init(message: "No project path provided and no current project is open. Specify 'path'."))
            }
            do {
                let bytes = try saveProjectHeadless(to: targetURL)
                return .success([
                    "path": targetURL.path,
                    "item_count": items.count,
                    "group_count": groups.count,
                    "bytes_written": bytes,
                ])
            } catch {
                return .failure(.init(message: "Failed to save project: \(error.localizedDescription)"))
            }

        case "open_project":
            guard let rawPath = args["path"] as? String,
                  !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.init(message: "Parameter 'path' is required."))
            }
            let url = URL(fileURLWithPath: rawPath)
            do {
                let info = try await loadProjectHeadless(from: url)
                return .success(info)
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Failed to open project: \(error.localizedDescription)"))
            }

        case "create_subclip":
            let sourceID = (args["source_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let pathArg = (args["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard sourceID != nil || pathArg != nil else {
                return .failure(.init(message: "Provide either 'source_id' or 'path'."))
            }
            let audioOnly = args["audio_only"] as? Bool ?? false
            let muteAudio = args["mute_audio"] as? Bool ?? false
            guard !(audioOnly && muteAudio) else {
                return .failure(.init(message: "Parameters 'audio_only' and 'mute_audio' cannot both be true."))
            }
            let placementSpec: PlacementSpec
            switch parsePlacementSpec(args) {
            case .success(let spec): placementSpec = spec
            case .failure(let err): return .failure(err)
            }
            let quantizeToFrames = placementSpec.quantizeToFrames

            let donor: CanvasItem
            let sourceFromPath: Bool
            if let sourceID {
                guard let uuid = UUID(uuidString: sourceID),
                      let found = item(with: uuid) else {
                    return .failure(.init(message: "Source clip not found: \(sourceID)"))
                }
                guard !found.isTimeline else {
                    return .failure(.init(message: "Cannot create a subclip from a Timeline block."))
                }
                guard found.state == .ready else {
                    return .failure(.init(message: "Source clip is not ready."))
                }
                donor = found
                sourceFromPath = false
            } else {
                let path = pathArg!
                let url = URL(fileURLWithPath: path)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    return .failure(.init(message: "File not found: \(path)"))
                }
                guard isVideo(url) else {
                    return .failure(.init(message: "Unsupported file format: \(path)"))
                }
                let stdURL = url.standardizedFileURL
                let isAudioOnlyFile = isAudioFile(url)
                if let existing = registry.values.first(where: {
                    !$0.isTimeline && $0.state == .ready
                        && $0.url.standardizedFileURL == stdURL
                        && (isAudioOnlyFile ? $0.kind == .audio : $0.kind == .video)
                }) {
                    donor = existing
                } else {
                    let temp = isAudioOnlyFile
                        ? CanvasItem(audioFileAt: url, origin: .zero)
                        : CanvasItem(url: url, origin: .zero)
                    await temp.load(skipPoster: true)
                    guard temp.state == .ready else {
                        return .failure(.init(message: "Failed to load media file: \(path)"))
                    }
                    donor = temp
                }
                sourceFromPath = true
            }

            if muteAudio && donor.kind == .audio {
                return .failure(.init(message: "Cannot mute an audio-only source."))
            }

            if audioOnly {
                var hasAudio = (!sourceFromPath && donor.audio != nil) || donor.hasNativeAudio
                if !hasAudio {
                    let tracks = (try? await donor.asset.loadTracks(withMediaType: .audio)) ?? []
                    hasAudio = !tracks.isEmpty
                }
                guard hasAudio else {
                    return .failure(.init(message: "Source has no audio track."))
                }
            }

            guard donor.fileDuration > 0 else {
                return .failure(.init(message: "Source clip has zero duration."))
            }

            let startArg = doubleArg(args, "start")
            let endArg = doubleArg(args, "end")
            let durationArg = doubleArg(args, "duration")

            let rawStart: Double
            let rawEnd: Double
            if !sourceFromPath {
                rawStart = startArg ?? donor.sourceStart
                if let e = endArg {
                    rawEnd = e
                } else if let d = durationArg {
                    rawEnd = rawStart + d
                } else if startArg != nil {
                    rawEnd = donor.fileDuration
                } else {
                    rawEnd = donor.sourceStart + donor.duration
                }
            } else {
                rawStart = startArg ?? 0
                if let e = endArg {
                    rawEnd = e
                } else if let d = durationArg {
                    rawEnd = rawStart + d
                } else {
                    rawEnd = donor.fileDuration
                }
            }

            guard rawEnd > rawStart else {
                return .failure(.init(message: "Invalid subclip range: end (\(rawEnd)s) must be greater than start (\(rawStart)s)."))
            }
            guard rawStart < donor.fileDuration else {
                return .failure(.init(message: "Invalid subclip range: start (\(rawStart)s) exceeds file duration (\(donor.fileDuration)s)."))
            }

            let fps = ProjectSettings.shared.frameRate.fps
            let minDur = 1.0 / fps
            var clampedStart = max(0, min(rawStart, max(0, donor.fileDuration - minDur)))
            let clampedEnd = max(clampedStart + minDur, min(rawEnd, donor.fileDuration))
            var dur = clampedEnd - clampedStart
            if quantizeToFrames {
                clampedStart = (clampedStart * fps).rounded() / fps
                clampedStart = max(0, min(clampedStart, max(0, donor.fileDuration - minDur)))
                dur = max(minDur, (dur * fps).rounded() / fps)
                dur = min(dur, max(minDur, donor.fileDuration - clampedStart))
            } else {
                dur = max(minDur, min(dur, max(minDur, donor.fileDuration - clampedStart)))
            }

            let audioMode: CanvasItem.SubclipAudioMode = audioOnly ? .audioOnly : (muteAudio ? .mute : .inherit)
            let subclip = CanvasItem(
                subclipOf: donor,
                sourceStart: clampedStart,
                duration: dur,
                origin: .zero,
                audioMode: audioMode,
                sourceFromPath: sourceFromPath
            )

            let defaultFallback: () -> CGPoint = {
                if placementSpec.hasExplicitCoordinates {
                    let center = self.toWorld(self.viewCenter)
                    return CGPoint(x: Timeline.snap(center.x), y: Timeline.snap(center.y))
                } else if !sourceFromPath {
                    return CGPoint(
                        x: donor.frame.minX,
                        y: Timeline.snap(donor.frame.maxY + Timeline.secondWidth * 5)
                    )
                } else {
                    let center = self.toWorld(self.viewCenter)
                    return Timeline.snap(CGPoint(x: center.x, y: center.y - Timeline.defaultClipHeight / 2))
                }
            }

            let resolved: ResolvedPlacement
            switch resolvePlacement(
                placementSpec,
                itemWidth: subclip.frame.width,
                itemHeight: subclip.frame.height,
                fallbackOrigin: defaultFallback
            ) {
            case .success(let r): resolved = r
            case .failure(let err): return .failure(err)
            }

            let before = snapshot()
            subclip.frame.origin = resolved.origin
            subclip.trackLayer = resolved.resolvedLayer
            resolved.ownerBlock?.expandTrackEnvelope(for: subclip.frame)
            recordUndo(before, name: "Create Subclip")
            registry[subclip.id] = subclip
            items.append(subclip)
            noAnimation { worldLayer.addSublayer(subclip.layer) }
            selection = [subclip.id]
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["item": mcpItem(subclip)])

        case "import_media":
            guard let rawPaths = args["paths"] as? [String], !rawPaths.isEmpty else {
                return .failure(.init(message: "Parameter 'paths' must be a non-empty array of file paths."))
            }
            let placementSpec: PlacementSpec
            switch parsePlacementSpec(args) {
            case .success(let spec): placementSpec = spec
            case .failure(let err): return .failure(err)
            }
            var urls: [URL] = []
            for p in rawPaths {
                let u = URL(fileURLWithPath: p)
                guard FileManager.default.fileExists(atPath: u.path) else {
                    return .failure(.init(message: "File not found: \(p)"))
                }
                guard isVideo(u) else {
                    return .failure(.init(message: "Unsupported file format: \(p)"))
                }
                urls.append(u)
            }

            let epoch = projectEpoch
            MediaCache.shared.invalidateInMemoryKeys(for: urls)
            WaveformCache.shared.invalidate(urls: urls)

            if placementSpec.hasSemanticAnchor {
                // Validate anchor before awaiting or mutating canvas.
                if case .failure(let err) = resolvePlacement(
                    placementSpec,
                    itemWidth: Timeline.width(forSeconds: 10),
                    itemHeight: Timeline.defaultClipHeight
                ) {
                    return .failure(err)
                }

                var created: [CanvasItem] = []
                created.reserveCapacity(urls.count)
                for url in urls {
                    let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: .zero) : CanvasItem(url: url, origin: .zero)
                    created.append(item)
                }

                var aborted = false
                for item in created {
                    if Task.isCancelled || projectEpoch != epoch {
                        aborted = true
                        break
                    }
                    await item.load()
                }
                guard !aborted, !Task.isCancelled, projectEpoch == epoch else {
                    var avGarbage: [AnyObject] = []
                    for item in created {
                        avGarbage.append(contentsOf: item.prepareForTeardown())
                    }
                    releaseAVHandlesOffMain(avGarbage)
                    return .failure(.init(message: "Operation cancelled."))
                }

                let before = snapshot()
                var newIDs: Set<UUID> = []
                for item in created {
                    registry[item.id] = item
                    items.append(item)
                    newIDs.insert(item.id)
                    noAnimation { worldLayer.addSublayer(item.layer) }
                }

                let gapW = Timeline.width(forSeconds: quantizeSeconds(placementSpec.gapSeconds, enabled: placementSpec.quantizeToFrames))

                if placementSpec.beforeItemID != nil {
                    let totalWidth = created.reduce(CGFloat(0)) { $0 + $1.frame.width }
                        + CGFloat(max(0, created.count - 1)) * gapW
                    if case .success(let firstRes) = resolvePlacement(
                        placementSpec,
                        itemWidth: totalWidth,
                        itemHeight: created[0].frame.height,
                        excludingIDs: newIDs
                    ) {
                        var cursorX = firstRes.origin.x
                        for item in created {
                            item.frame.origin = CGPoint(x: cursorX, y: firstRes.origin.y)
                            item.trackLayer = firstRes.resolvedLayer
                            firstRes.ownerBlock?.expandTrackEnvelope(for: item.frame)
                            cursorX = item.frame.maxX + gapW
                        }
                    }
                } else {
                    var remainingIDs = newIDs
                    var firstOwner: CanvasItem? = nil
                    var firstLayer: Int? = nil
                    for (i, item) in created.enumerated() {
                        if i == 0 {
                            if case .success(let r) = resolvePlacement(
                                placementSpec,
                                itemWidth: item.frame.width,
                                itemHeight: item.frame.height,
                                excludingIDs: remainingIDs
                            ) {
                                item.frame.origin = r.origin
                                item.trackLayer = r.resolvedLayer
                                r.ownerBlock?.expandTrackEnvelope(for: item.frame)
                                firstOwner = r.ownerBlock
                                firstLayer = r.resolvedLayer
                            }
                        } else {
                            let prev = created[i - 1]
                            let nextX = prev.frame.maxX + gapW
                            let nextY: CGFloat
                            if placementSpec.aboveItemID != nil {
                                nextY = prev.frame.maxY - item.frame.height
                            } else if let owner = firstOwner, let layer = firstLayer {
                                let existing = attachedClips(to: owner).filter { !remainingIDs.contains($0.id) }
                                nextY = laneYOrigin(for: owner, layer: layer, itemHeight: item.frame.height, among: existing)
                            } else {
                                nextY = prev.frame.minY
                            }
                            item.frame.origin = CGPoint(x: nextX, y: nextY)
                            item.trackLayer = firstLayer
                            firstOwner?.expandTrackEnvelope(for: item.frame)
                        }
                        remainingIDs.remove(item.id)
                    }
                }

                recordUndo(before, name: urls.count == 1 ? "Add Clip" : "Add Clips")
                selection = newIDs
                noAnimation { updateOverlay() }
                updateFilmstrips()
                updateHover()
                return .success(["items": created.map { mcpItem($0) }])
            }

            let h = Timeline.defaultClipHeight * 1.5
            let gap = Timeline.secondWidth * 5
            let total = CGFloat(urls.count) * h + CGFloat(urls.count - 1) * gap
            let anchorX = doubleArg(args, "x").map { CGFloat($0) } ?? toWorld(viewCenter).x
            let anchorY = doubleArg(args, "y").map { CGFloat($0) } ?? toWorld(viewCenter).y
            let x = Timeline.snap(anchorX)
            let y0 = Timeline.snap(anchorY - total / 2)

            var created: [CanvasItem] = []
            created.reserveCapacity(urls.count)
            for (i, url) in urls.enumerated() {
                let origin = CGPoint(x: x, y: y0 + CGFloat(i) * (h + gap))
                let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: origin) : CanvasItem(url: url, origin: origin)
                created.append(item)
            }

            var aborted = false
            for item in created {
                if Task.isCancelled || projectEpoch != epoch {
                    aborted = true
                    break
                }
                await item.load()
            }
            guard !aborted, !Task.isCancelled, projectEpoch == epoch else {
                var avGarbage: [AnyObject] = []
                for item in created {
                    avGarbage.append(contentsOf: item.prepareForTeardown())
                }
                releaseAVHandlesOffMain(avGarbage)
                return .failure(.init(message: "Operation cancelled."))
            }

            let before = snapshot()
            var newIDs: Set<UUID> = []
            for item in created {
                registry[item.id] = item
                items.append(item)
                newIDs.insert(item.id)
                noAnimation { worldLayer.addSublayer(item.layer) }
            }
            recordUndo(before, name: urls.count == 1 ? "Add Clip" : "Add Clips")
            selection = newIDs
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["items": created.map { mcpItem($0) }])

        case "import_fcpxml":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return .failure(.init(message: "Parameter 'path' is required."))
            }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "File not found: \(path)"))
            }
            let xArg = doubleArg(args, "x")
            let yArg = doubleArg(args, "y")
            let anchor: CGPoint?
            if xArg != nil || yArg != nil {
                let center = toWorld(viewCenter)
                anchor = CGPoint(x: xArg ?? Double(center.x), y: yArg ?? Double(center.y))
            } else {
                anchor = nil
            }
            let applyFR = args["apply_frame_rate"] as? Bool ?? true
            return await importFCPXML(url, at: anchor, applyFrameRate: applyFR)

        case "add_timeline":
            let size = CanvasItem.timelineSize
            let center = toWorld(viewCenter)
            let cx = doubleArg(args, "x").map { CGFloat($0) } ?? center.x
            let cy = doubleArg(args, "y").map { CGFloat($0) } ?? center.y
            recordUndo(snapshot(), name: "Add Timeline")
            let block = CanvasItem(timelineAt: Timeline.snap(CGPoint(x: cx - size.width / 2, y: cy - size.height / 2)))
            if let title = args["title"] as? String, !title.trimmingCharacters(in: .whitespaces).isEmpty {
                block.title = title
            }
            registry[block.id] = block
            items.append(block)
            noAnimation { worldLayer.addSublayer(block.layer) }
            selection = [block.id]
            noAnimation { updateOverlay() }
            return .success(["timeline": mcpItem(block)])

        case "rename_timeline":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline block not found."))
            }
            guard let title = args["title"] as? String else {
                return .failure(.init(message: "Parameter 'title' is required."))
            }
            recordUndo(snapshot(), name: "Rename Timeline")
            block.title = title
            noAnimation { updateOverlay() }
            return .success(["timeline": mcpItem(block)])

        case "move_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Parameter 'ids' must be a non-empty array of UUIDs."))
            }
            let targets = rawIDs.compactMap { UUID(uuidString: $0) }.compactMap { item(with: $0) }
            guard !targets.isEmpty else {
                return .failure(.init(message: "No objects found for the specified IDs."))
            }
            let placementSpec: PlacementSpec
            switch parsePlacementSpec(args) {
            case .success(let spec): placementSpec = spec
            case .failure(let err): return .failure(err)
            }
            let snapToGrid = args["snap_to_grid"] as? Bool ?? false
            let movedTimelineIDs = Set(targets.filter(\.isTimeline).map(\.id))

            func shiftTarget(_ t: CanvasItem, dx: CGFloat, dy: CGFloat, snap: Bool) {
                let oldY = t.frame.minY
                let rawNext = CGPoint(x: t.frame.minX + dx, y: t.frame.minY + dy)
                let next = snap ? Timeline.snap(rawNext) : rawNext
                let actualDY = next.y - oldY
                t.frame.origin = next
                if t.isTimeline {
                    t.timelineBaseY += actualDY
                    t.trackEnvelopeTop += actualDY
                    t.trackEnvelopeBottom += actualDY
                } else if abs(actualDY) > 0.001, t.trackLayer != nil {
                    if let owner = ownerTimeline(of: t) {
                        if !movedTimelineIDs.contains(owner.id),
                           let layer = t.trackLayer,
                           !isTrackLayerConsistent(layer, frame: t.frame, on: owner) {
                            t.trackLayer = nil
                        }
                    } else {
                        t.trackLayer = nil
                    }
                }
            }

            if placementSpec.hasSemanticAnchor {
                let first = targets[0]
                let resolved: ResolvedPlacement
                switch resolvePlacement(
                    placementSpec,
                    itemWidth: first.frame.width,
                    itemHeight: first.frame.height,
                    excludingIDs: Set(targets.map(\.id))
                ) {
                case .success(let r): resolved = r
                case .failure(let err): return .failure(err)
                }
                let before = snapshot()
                let targetOrigin = snapToGrid ? Timeline.snap(resolved.origin) : resolved.origin
                let dx = targetOrigin.x - first.frame.minX
                let dy = targetOrigin.y - first.frame.minY
                for t in targets {
                    shiftTarget(t, dx: dx, dy: dy, snap: false)
                }
                if !first.isTimeline {
                    first.trackLayer = resolved.resolvedLayer
                }
                if let owner = resolved.ownerBlock {
                    for t in targets where !t.isTimeline {
                        owner.expandTrackEnvelope(for: t.frame)
                    }
                }
                recordUndo(before, name: "Move")
            } else if doubleArg(args, "x") != nil || doubleArg(args, "y") != nil {
                recordUndo(snapshot(), name: "Move")
                let first = targets[0]
                let targetX = doubleArg(args, "x").map { CGFloat($0) } ?? first.frame.minX
                let targetY = doubleArg(args, "y").map { CGFloat($0) } ?? first.frame.minY
                let newFirst = snapToGrid ? Timeline.snap(CGPoint(x: targetX, y: targetY)) : CGPoint(x: targetX, y: targetY)
                let dx = newFirst.x - first.frame.minX
                let dy = newFirst.y - first.frame.minY
                for t in targets {
                    shiftTarget(t, dx: dx, dy: dy, snap: false)
                }
            } else {
                recordUndo(snapshot(), name: "Move")
                let dx = CGFloat(doubleArg(args, "dx") ?? 0)
                let dy = CGFloat(doubleArg(args, "dy") ?? 0)
                for t in targets {
                    shiftTarget(t, dx: dx, dy: dy, snap: snapToGrid)
                }
            }
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["items": targets.map { mcpItem($0) }])

        case "split_clip":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), clip.state == .ready else {
                return .failure(.init(message: "Clip not found or not ready."))
            }
            guard let atSec = doubleArg(args, "at_seconds") else {
                return .failure(.init(message: "Parameter 'at_seconds' is required."))
            }
            let rate = ProjectSettings.shared.frameRate
            let t = rate.quantize(atSec)
            let oneFrame = 1 / rate.fps
            guard t >= oneFrame - 1e-6, clip.duration - t >= oneFrame - 1e-6 else {
                return .failure(.init(message: "Split point must be at least 1 frame from the clip edges (duration: \(clip.duration)s)."))
            }
            stopPlayback()
            miniPlayer.detach(itemID: clip.id)
            let undoState = snapshot()
            guard let right = clip.split(at: t),
                  let idx = items.firstIndex(where: { $0 === clip }) else {
                return .failure(.init(message: "Failed to split clip."))
            }
            items.insert(right, at: idx + 1)
            registry[right.id] = right
            recordUndo(undoState, name: "Split")
            for i in groups.indices where groups[i].members.contains(clip.id) { groups[i].members.insert(right.id) }
            noAnimation {
                if clip.layer.superlayer === worldLayer {
                    worldLayer.insertSublayer(right.layer, above: clip.layer)
                }
            }
            selection = [right.id]
            playhead = (right.id, 0)
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["left": mcpItem(clip), "right": mcpItem(right)])

        case "trim_clip":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), clip.state == .ready else {
                return .failure(.init(message: "Clip not found or not ready."))
            }
            let minDur = 1 / ProjectSettings.shared.frameRate.fps
            var newStart = doubleArg(args, "source_start") ?? clip.sourceStart
            newStart = max(0, min(newStart, max(0, clip.fileDuration - minDur)))
            var newDur = doubleArg(args, "duration") ?? clip.duration
            newDur = max(minDur, min(newDur, max(minDur, clip.fileDuration - newStart)))
            let newMinX = doubleArg(args, "x").map { CGFloat($0) } ?? clip.frame.minX

            recordUndo(snapshot(), name: "Trim")
            stopPlayback()
            cachedSequence = nil
            miniPlayer.detach(itemID: clip.id)
            clip.trim(sourceStart: newStart, duration: newDur, minX: newMinX)
            if let ph = playhead, ph.itemID == clip.id {
                playhead = (clip.id, min(max(ph.time, 0), clip.duration))
            }
            refreshActiveSubtitle()
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["item": mcpItem(clip)])

        case "delete_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Parameter 'ids' must be a non-empty array of UUIDs."))
            }
            let ids = Set(rawIDs.compactMap { UUID(uuidString: $0) })
            let existing = items.filter { ids.contains($0.id) }
            guard !existing.isEmpty else {
                return .failure(.init(message: "Objects not found."))
            }
            let deletedIDSet = Set(existing.map(\.id))
            if let block = renamingBlock, deletedIDSet.contains(block.id) {
                endRename(commit: false)
            }
            recordUndo(snapshot(), name: "Delete")
            for item in existing {
                item.cancelFilmstrip()
                item.layer.removeFromSuperlayer()
                labels.removeValue(forKey: item.id)?.removeFromSuperlayer()
                miniPlayer.detach(itemID: item.id)
            }
            if let ph = playhead, deletedIDSet.contains(ph.itemID) { playhead = nil }
            if playingChain.contains(where: { deletedIDSet.contains($0.id) }) { stopPlayback() }
            cachedSequence = nil
            for i in groups.indices { groups[i].members.subtract(deletedIDSet) }
            groups.removeAll { $0.members.isEmpty }
            dropStaleEditing()
            items.removeAll { deletedIDSet.contains($0.id) }
            selection.subtract(deletedIDSet)
            if let hID = hoveredID, deletedIDSet.contains(hID) { hoveredID = nil }
            refreshActiveSubtitle()
            noAnimation { updateOverlay() }
            updateHover()
            return .success(["deleted_ids": existing.map { $0.id.uuidString }])

        case "select_items":
            guard let rawIDs = args["ids"] as? [String] else {
                return .failure(.init(message: "Parameter 'ids' must be an array of UUIDs."))
            }
            let valid = Set(rawIDs.compactMap { UUID(uuidString: $0) }.filter { id in items.contains { $0.id == id } })
            selection = valid
            noAnimation { updateOverlay() }
            return .success(["selection": valid.map { $0.uuidString }.sorted()])

        case "detach_audio":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let video = item(with: uuid), video.kind == .video else {
                return .failure(.init(message: "Video clip not found."))
            }
            guard video.audibleRange != nil else {
                return .failure(.init(message: "Video clip has no audio track."))
            }
            selection = [video.id]
            detachAudio(nil)
            let createdAudio = selection.compactMap { item(with: $0) }.first
            return .success([
                "video": mcpItem(video),
                "audio": createdAudio.map { mcpItem($0) } ?? NSNull(),
            ])

        case "merge_audio":
            guard let vidStr = args["video_id"] as? String, let vidUUID = UUID(uuidString: vidStr),
                  let audStr = args["audio_id"] as? String, let audUUID = UUID(uuidString: audStr),
                  let video = item(with: vidUUID), video.kind == .video, video.state == .ready,
                  let audio = item(with: audUUID), audio.kind == .audio, audio.state == .ready else {
                return .failure(.init(message: "Provide valid video_id and audio_id."))
            }
            guard video.audibleRange == nil else {
                return .failure(.init(message: "Video clip already has audio."))
            }
            selection = [video.id, audio.id]
            mergeAudio(nil)
            return .success(["video": mcpItem(video)])

        case "group_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Parameter 'ids' must be a non-empty array of UUIDs."))
            }
            let valid = Set(rawIDs.compactMap { UUID(uuidString: $0) }.filter { item(with: $0)?.isTimeline == false })
            guard !valid.isEmpty else {
                return .failure(.init(message: "No eligible clips to group."))
            }
            selection = valid
            groupSelection(nil)
            if let customName = args["name"] as? String, !customName.isEmpty, let idx = groups.indices.last {
                groups[idx].name = customName
                noAnimation { updateOverlay() }
            }
            let group = groups.last.map { mcpGroup($0) }
            return .success(["group": group ?? NSNull()])

        case "ungroup_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Parameter 'ids' must be a non-empty array of UUIDs."))
            }
            let ids = Set(rawIDs.compactMap { UUID(uuidString: $0) })
            let undoState = snapshot()
            let before = groups.count
            groups.removeAll { ids.contains($0.id) || !$0.members.isDisjoint(with: ids) }
            let removed = before - groups.count
            if removed > 0 { recordUndo(undoState, name: "Ungroup") }
            dropStaleEditing()
            noAnimation { updateOverlay() }
            return .success(["ungrouped_count": removed])

        case "set_project_settings":
            if let frTitle = args["frame_rate"] as? String {
                guard let fr = FrameRate.all.first(where: { $0.title == frTitle }) else {
                    return .failure(.init(message: "Unknown frame rate: \(frTitle)"))
                }
                ProjectSettings.shared.frameRate = fr
            }
            if let hide = boolArg(args, "hide_clip_names") {
                ProjectSettings.shared.hideClipNames = hide
            }
            if let showSubs = boolArg(args, "show_subtitles") {
                ProjectSettings.shared.showSubtitles = showSubs
            }
            if args["audio_crossfade_frames"] != nil {
                guard let cf = intArg(args, "audio_crossfade_frames") else {
                    return .failure(.init(message: "Parameter 'audio_crossfade_frames' must be an integer (0..12)."))
                }
                ProjectSettings.shared.audioCrossfadeFrames = min(max(cf, 0), 12)
            }
            return .success([
                "frame_rate": ProjectSettings.shared.frameRate.title,
                "fps": ProjectSettings.shared.frameRate.fps,
                "hide_clip_names": ProjectSettings.shared.hideClipNames,
                "show_subtitles": ProjectSettings.shared.showSubtitles,
                "audio_crossfade_frames": ProjectSettings.shared.audioCrossfadeFrames,
            ])

        case "export_timeline":
            guard let outPath = args["output_path"] as? String, !outPath.isEmpty else {
                return .failure(.init(message: "Parameter 'output_path' is required."))
            }
            let block: CanvasItem?
            if let tlID = args["timeline_id"] as? String, let uuid = UUID(uuidString: tlID) {
                block = item(with: uuid).flatMap { $0.isTimeline ? $0 : nil }
            } else {
                block = targetBlock(nil)
            }
            guard let timeline = block else {
                return .failure(.init(message: "Timeline block not found."))
            }
            let x0 = timeline.frame.maxX
            let sw = Timeline.secondWidth
            let clips = attachedClips(to: timeline).filter { $0.frame.maxX > x0 + 0.01 }
            guard !clips.isEmpty else {
                return .failure(.init(message: "No video attached to Timeline block '\(timeline.name)'."))
            }
            stopPlayback()
            let layers = clips.map {
                SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
            }
            let outURL = URL(fileURLWithPath: outPath)
            let result = await TimelineExporter.exportHeadless(
                layers: layers, fps: ProjectSettings.shared.frameRate.fps, to: outURL
            )
            switch result {
            case .success(let duration):
                return .success([
                    "output_path": outURL.path,
                    "timeline_id": timeline.id.uuidString,
                    "timeline_name": timeline.name,
                    "duration_seconds": duration,
                    "clip_count": clips.count,
                ])
            case .failure(let err):
                return .failure(err)
            }

        case "undo":
            guard let um = window?.undoManager, um.canUndo, isIdle else {
                return .failure(.init(message: "Nothing to undo."))
            }
            let actionName = um.undoActionName
            um.undo()
            return .success(["undone": actionName])

        case "redo":
            guard let um = window?.undoManager, um.canRedo, isIdle else {
                return .failure(.init(message: "Nothing to redo."))
            }
            let actionName = um.redoActionName
            um.redo()
            return .success(["redone": actionName])

        case "list_whisper_models":
            let mgr = WhisperModelManager.shared
            let models: [[String: Any]] = WhisperModelSpec.all.map { spec in
                var entry: [String: Any] = [
                    "id": spec.id,
                    "engine": spec.engine.rawValue,
                    "title": spec.title,
                    "size": spec.sizeLabel,
                    "note": spec.note,
                    "downloaded": mgr.isDownloaded(spec.id),
                    "selected": mgr.selectedModelID == spec.id,
                ]
                if let languages = spec.languages {
                    entry["languages"] = languages
                }
                return entry
            }
            return .success([
                "selected_engine": mgr.selectedEngine.rawValue,
                "engines": SpeechEngine.allCases.map(\.rawValue),
                "selected_model_id": mgr.selectedModelID,
                "selected_language": mgr.selectedLanguageCode,
                "downloading_model_id": mgr.downloadingModelID ?? NSNull(),
                "download_progress": mgr.downloadProgress,
                "models_dir": mgr.modelsBaseURL.path,
                "models": models,
            ])

        case "download_whisper_model":
            let mgr = WhisperModelManager.shared
            let targetID = (args["model_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mgr.selectedModelID
            let shouldSelect = args["select"] as? Bool ?? true
            let engine = WhisperModelSpec.engine(for: targetID)
            do {
                let folder = try await mgr.download(modelID: targetID)
                let canSelect = WhisperModelSpec.all.contains(where: { $0.id == targetID })
                    || TinyASREngine.validPackName(from: targetID) != nil
                if shouldSelect, canSelect {
                    mgr.selectedModelID = targetID
                }
                return .success([
                    "model_id": targetID,
                    "engine": engine.rawValue,
                    "folder": folder.path,
                    "selected": mgr.selectedModelID == targetID,
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Failed to download model: \(error.localizedDescription)"))
            }

        case "transcribe_clip":
            let url: URL
            var targetClip: CanvasItem? = nil
            var startSec: Double? = nil
            var durSec: Double? = nil
            var timestampShift: Double = 0
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline else {
                    return .failure(.init(message: "Clip not found: \(idStr)"))
                }
                guard clip.state == .ready else {
                    return .failure(.init(message: "Clip is not ready."))
                }
                guard let source = resolveTranscriptionSource(for: clip) else {
                    return .failure(.init(message: "Clip '\(clip.name)' has no audible audio track to transcribe."))
                }
                targetClip = clip
                url = source.url
                startSec = source.start
                durSec = source.duration
                timestampShift = source.timestampShift
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Provide a clip 'id' or a file 'path'."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "File not found: \(url.path)"))
            }
            let engine: SpeechEngine?
            if let rawEngine = (args["engine"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawEngine.isEmpty {
                guard let parsed = SpeechEngine(rawValue: rawEngine.lowercased()) else {
                    let valid = SpeechEngine.allCases.map(\.rawValue).joined(separator: ", ")
                    return .failure(.init(message: "Invalid speech engine '\(rawEngine)'. Valid options: \(valid)."))
                }
                engine = parsed
            } else {
                engine = nil
            }
            let language = args["language"] as? String
            let modelID = args["model_id"] as? String
            let context = args["context"] as? String
            let autoDownload = args["auto_download"] as? Bool ?? false
            let wordTimestamps = args["word_timestamps"] as? Bool ?? true
            let epoch = projectEpoch
            let progressTargets: [CanvasItem]
            if let targetClip {
                progressTargets = [targetClip]
            } else {
                let stdPath = url.standardizedFileURL.path
                progressTargets = items.filter { !$0.isTimeline && $0.url.standardizedFileURL.path == stdPath }
            }
            for c in progressTargets { c.transcriptionProgress = 0.05 }
            do {
                let out = try await WhisperModelManager.shared.transcribe(
                    url: url,
                    start: startSec,
                    duration: durSec,
                    language: language,
                    modelID: modelID,
                    engine: engine,
                    context: context,
                    autoDownload: autoDownload,
                    wordTimestamps: wordTimestamps,
                    onProgress: { [weak self] p in
                        Task { @MainActor in
                            guard let self, self.projectEpoch == epoch else { return }
                            for c in progressTargets { c.transcriptionProgress = p }
                        }
                    }
                )
                guard !Task.isCancelled, projectEpoch == epoch,
                      (targetClip == nil || item(with: targetClip!.id) != nil) else {
                    finishTranscriptionProgress(on: progressTargets, succeeded: false)
                    return .failure(.init(message: "Transcription cancelled."))
                }
                let segments = shiftTranscriptSegments(out.segments, by: timestampShift)
                let before = snapshot()
                applySubtitles(segments, to: targetClip, matchingURL: targetClip == nil ? url : nil)
                if before != snapshot() {
                    recordUndo(before, name: "Transcribe")
                }
                finishTranscriptionProgress(on: progressTargets, succeeded: true)
                let hasWordTimestamps = segments.contains { !($0.words?.isEmpty ?? true) }
                return .success([
                    "engine": WhisperModelSpec.engine(for: out.model).rawValue,
                    "model": out.model,
                    "language": out.language,
                    "text": out.text,
                    "subtitles_applied": true,
                    "has_word_timestamps": hasWordTimestamps,
                    "segments": segments.map { mcpTranscriptSegment($0, includeWords: wordTimestamps) },
                ])
            } catch is CancellationError {
                finishTranscriptionProgress(on: progressTargets, succeeded: false)
                return .failure(.init(message: "Transcription cancelled."))
            } catch let err as MCPError {
                finishTranscriptionProgress(on: progressTargets, succeeded: false)
                return .failure(err)
            } catch {
                finishTranscriptionProgress(on: progressTargets, succeeded: false)
                if Task.isCancelled {
                    return .failure(.init(message: "Transcription cancelled."))
                }
                return .failure(.init(message: "Transcription failed: \(error.localizedDescription)"))
            }

        case "get_transcript":
            return mcpGetTranscript(args)

        case "search_transcript":
            return mcpSearchTranscript(args)

        case "analyze_audio":
            return await mcpAnalyzeAudio(args)

        case "detect_scenes":
            return await mcpDetectScenes(args)

        case "render_contact_sheet":
            let url: URL
            var clipStart: Double = 0
            var clipDur: Double? = nil
            var isClipTarget = false
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline, clip.kind == .video else {
                    return .failure(.init(message: "Video clip not found: \(idStr)"))
                }
                isClipTarget = true
                url = clip.url
                if clip.state == .ready, clip.duration > 0 {
                    clipStart = clip.sourceStart
                    clipDur = clip.duration
                }
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Provide a video clip 'id' or a video file 'path'."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "File not found: \(url.path)"))
            }

            let timeSpace = (args["time_space"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? "source"
            guard timeSpace == "source" || timeSpace == "clip" else {
                return .failure(.init(message: "Invalid 'time_space': expected 'source' or 'clip'."))
            }

            var explicitTimestamps: [Double]? = nil
            if let rawTs = args["timestamps"] {
                guard let arr = rawTs as? [Any], !arr.isEmpty else {
                    return .failure(.init(message: "'timestamps' must be a non-empty array of numbers."))
                }
                var parsed: [Double] = []
                parsed.reserveCapacity(arr.count)
                for elem in arr {
                    if let n = elem as? NSNumber {
                        guard CFGetTypeID(n) != CFBooleanGetTypeID() else {
                            return .failure(.init(message: "'timestamps' must contain only finite numbers."))
                        }
                        let d = n.doubleValue
                        guard d.isFinite else {
                            return .failure(.init(message: "'timestamps' must contain only finite numbers."))
                        }
                        parsed.append(d)
                    } else if let d = elem as? Double, d.isFinite {
                        parsed.append(d)
                    } else if let i = elem as? Int {
                        parsed.append(Double(i))
                    } else {
                        return .failure(.init(message: "'timestamps' must contain only finite numbers."))
                    }
                }
                explicitTimestamps = parsed
            }

            let startArg = doubleArg(args, "start")
            if args["start"] != nil && startArg == nil {
                return .failure(.init(message: "'start' must be a finite number."))
            }
            let durArg = doubleArg(args, "duration")
            if args["duration"] != nil {
                guard let d = durArg, d > 0 else {
                    return .failure(.init(message: "'duration' must be a positive number."))
                }
            }

            var startSec: Double = 0
            var durSec: Double? = nil
            var mappedTimestamps: [Double]? = nil

            if isClipTarget {
                if let ts = explicitTimestamps {
                    mappedTimestamps = (timeSpace == "clip") ? ts.map { clipStart + $0 } : ts
                } else {
                    if let s = startArg {
                        startSec = (timeSpace == "clip") ? (clipStart + s) : s
                    } else {
                        startSec = clipStart
                    }
                    if let d = durArg {
                        durSec = d
                    } else if startArg != nil {
                        if let cd = clipDur, startSec < clipStart + cd {
                            durSec = max(0.05, (clipStart + cd) - startSec)
                        } else {
                            durSec = nil
                        }
                    } else {
                        durSec = clipDur
                    }
                }
            } else {
                startSec = startArg ?? 0
                durSec = durArg
                mappedTimestamps = explicitTimestamps
            }

            let frameCount = intArg(args, "frame_count") ?? 6
            let tileWidth = intArg(args, "tile_width") ?? 320
            let columns = intArg(args, "columns") ?? 3
            let outputPath = args["output_path"] as? String
            do {
                let out = try await ContactSheetRenderer.render(
                    url: url,
                    start: startSec,
                    duration: durSec,
                    timestamps: mappedTimestamps,
                    frameCount: frameCount,
                    tileWidth: tileWidth,
                    columns: columns,
                    outputPath: outputPath
                )
                return .success([
                    "output_path": out.outputPath,
                    "width": out.width,
                    "height": out.height,
                    "frame_count": out.frameCount,
                    "timestamps": out.timestamps,
                    "time_space": "source",
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Failed to render contact sheet: \(error.localizedDescription)"))
            }

        case "zoom_to_fit":
            zoomToFit(nil)
            return .success(["scale": Double(scale), "offset": ["x": Double(offset.x), "y": Double(offset.y)]])

        case "validate_timeline":
            return mcpValidateTimeline(args)

        case "render_timeline_sheet":
            return await mcpRenderTimelineSheet(args)

        case "inspect_cuts":
            return await mcpInspectCuts(args)

        case "add_marker":
            return mcpAddMarker(args)

        case "remove_marker":
            return mcpRemoveMarker(args)

        case "list_markers":
            return mcpListMarkers(args)

        case "set_clip_note":
            return mcpSetClipNote(args)

        case "set_group_color":
            return mcpSetGroupColor(args)

        case "focus_items":
            return mcpFocusItems(args)

        case "get_selection_context":
            return mcpGetSelectionContext(args)

        case "toggle_transcript_panel":
            let visibleArg = boolArg(args, "visible")
            var targetTimelineID: UUID?
            if let rawTL = args["timeline_id"] as? String, !rawTL.isEmpty {
                guard let uuid = UUID(uuidString: rawTL),
                      let block = item(with: uuid), block.isTimeline else {
                    return .failure(.init(message: "Timeline block not found: \(rawTL)"))
                }
                targetTimelineID = uuid
            }
            let shouldShow = visibleArg ?? !isTranscriptPanelVisible
            if shouldShow {
                showTranscriptPanel(timelineID: targetTimelineID)
            } else {
                closeTranscriptPanel()
            }
            return .success([
                "visible": isTranscriptPanelVisible,
                "timeline_id": targetTimelineID?.uuidString ?? NSNull(),
            ])

        case "set_clip_audio":
            var rawIDs: [String] = []
            if let single = args["id"] as? String, !single.isEmpty {
                rawIDs.append(single)
            }
            if let list = args["ids"] as? [String] {
                rawIDs.append(contentsOf: list)
            }
            guard !rawIDs.isEmpty else {
                return .failure(.init(message: "Provide 'id' or a non-empty 'ids' array of clip UUIDs."))
            }

            var seen = Set<UUID>()
            var targets: [CanvasItem] = []
            for raw in rawIDs {
                guard let uuid = UUID(uuidString: raw),
                      let clip = item(with: uuid), !clip.isTimeline else {
                    return .failure(.init(message: "Clip not found: \(raw)"))
                }
                if seen.insert(uuid).inserted {
                    targets.append(clip)
                }
            }

            let hasGain = args.keys.contains("gain_db")
            let hasFadeIn = args.keys.contains("fade_in_seconds")
            let hasFadeOut = args.keys.contains("fade_out_seconds")
            guard hasGain || hasFadeIn || hasFadeOut else {
                return .failure(.init(message: "Provide at least one of 'gain_db', 'fade_in_seconds', or 'fade_out_seconds'."))
            }

            var newGain: Double? = nil
            if hasGain {
                guard let g = doubleArg(args, "gain_db") else {
                    return .failure(.init(message: "Parameter 'gain_db' must be a finite number (-60..24)."))
                }
                newGain = min(max(g, -60.0), 24.0)
            }

            var newFadeIn: Double?? = nil
            if hasFadeIn {
                if args["fade_in_seconds"] is NSNull {
                    newFadeIn = .some(nil)
                } else if let v = doubleArg(args, "fade_in_seconds") {
                    newFadeIn = .some(v < 0 ? nil : min(v, 10.0))
                } else {
                    return .failure(.init(message: "Parameter 'fade_in_seconds' must be a number (0..10), negative, or null."))
                }
            }

            var newFadeOut: Double?? = nil
            if hasFadeOut {
                if args["fade_out_seconds"] is NSNull {
                    newFadeOut = .some(nil)
                } else if let v = doubleArg(args, "fade_out_seconds") {
                    newFadeOut = .some(v < 0 ? nil : min(v, 10.0))
                } else {
                    return .failure(.init(message: "Parameter 'fade_out_seconds' must be a number (0..10), negative, or null."))
                }
            }

            let before = snapshot()
            for clip in targets {
                if let g = newGain { clip.audioGainDB = g }
                if let fi = newFadeIn { clip.audioFadeInSeconds = fi }
                if let fo = newFadeOut { clip.audioFadeOutSeconds = fo }
            }
            if before != snapshot() {
                recordUndo(before, name: "Clip Audio")
            }
            cachedSequence = nil

            let updated: [[String: Any]] = targets.map { clip in
                [
                    "id": clip.id.uuidString,
                    "name": clip.name,
                    "audio_gain_db": round3(clip.audioGainDB),
                    "audio_fade_in_seconds": clip.audioFadeInSeconds.map { round3($0) } ?? NSNull(),
                    "audio_fade_out_seconds": clip.audioFadeOutSeconds.map { round3($0) } ?? NSNull(),
                    "has_audio": clip.audibleRange != nil,
                ]
            }
            return .success([
                "updated_count": updated.count,
                "clips": updated,
            ])

        case "export_fcpxml":
            guard let rawOutPath = args["output_path"] as? String,
                  !rawOutPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.init(message: "Parameter 'output_path' is required."))
            }
            let timeline: CanvasItem
            switch resolveTimelineBlock(args) {
            case .success(let block): timeline = block
            case .failure(let err): return .failure(err)
            }
            let exportClips = buildFCPXMLClips(for: timeline)
            guard !exportClips.isEmpty else {
                return .failure(.init(message: "No clips attached to Timeline block '\(timeline.name)'."))
            }
            var outURL = URL(fileURLWithPath: (rawOutPath as NSString).expandingTildeInPath)
            if outURL.pathExtension.isEmpty {
                outURL = outURL.appendingPathExtension("fcpxml")
            }
            let rate = ProjectSettings.shared.frameRate
            switch await FCPXMLExporter.exportHeadless(
                timelineName: timeline.name,
                clips: exportClips,
                frameRate: rate,
                to: outURL
            ) {
            case .success(let summary):
                return .success([
                    "output_path": summary.outputPath,
                    "timeline_id": timeline.id.uuidString,
                    "timeline_name": timeline.name,
                    "format_version": "1.10",
                    "fps": rate.fps,
                    "duration_seconds": round3(summary.durationSeconds),
                    "clip_count": summary.clipCount,
                    "asset_count": summary.assetCount,
                    "marker_count": summary.markerCount,
                ])
            case .failure(let err):
                return .failure(err)
            }

        default:
            return .failure(.init(message: "Unknown tool: \(name)"))
        }
    }

    // MARK: - Timeline QA Helpers (MCP)

    private func resolveTimelineBlock(_ args: [String: Any]) -> Result<CanvasItem, MCPError> {
        if let tlID = args["timeline_id"] as? String, !tlID.isEmpty {
            guard let uuid = UUID(uuidString: tlID),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline block not found: \(tlID)"))
            }
            return .success(block)
        }
        guard let block = targetBlock(nil) else {
            return .failure(.init(message: "Timeline block not found."))
        }
        return .success(block)
    }

    private func parseTimestampsArg(_ args: [String: Any]) -> Result<[Double]?, MCPError> {
        guard let rawTs = args["timestamps"] else { return .success(nil) }
        guard let arr = rawTs as? [Any], !arr.isEmpty else {
            return .failure(.init(message: "'timestamps' must be a non-empty array of numbers."))
        }
        var parsed: [Double] = []
        parsed.reserveCapacity(arr.count)
        for elem in arr {
            if let n = elem as? NSNumber {
                guard CFGetTypeID(n) != CFBooleanGetTypeID() else {
                    return .failure(.init(message: "'timestamps' must contain only finite numbers."))
                }
                let d = n.doubleValue
                guard d.isFinite else {
                    return .failure(.init(message: "'timestamps' must contain only finite numbers."))
                }
                parsed.append(d)
            } else if let d = elem as? Double, d.isFinite {
                parsed.append(d)
            } else if let i = elem as? Int {
                parsed.append(Double(i))
            } else {
                return .failure(.init(message: "'timestamps' must contain only finite numbers."))
            }
        }
        return .success(parsed)
    }

    private func mcpValidateTimeline(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let timeline: CanvasItem
        switch resolveTimelineBlock(args) {
        case .success(let block): timeline = block
        case .failure(let err): return .failure(err)
        }

        let flashGapMax = doubleArg(args, "flash_gap_max_seconds")
        if args["flash_gap_max_seconds"] != nil && flashGapMax == nil {
            return .failure(.init(message: "'flash_gap_max_seconds' must be a finite number."))
        }
        let minClipDur = doubleArg(args, "min_clip_duration_seconds")
        if args["min_clip_duration_seconds"] != nil && minClipDur == nil {
            return .failure(.init(message: "'min_clip_duration_seconds' must be a finite number."))
        }
        let midWordMargin = doubleArg(args, "mid_word_margin_seconds")
        if args["mid_word_margin_seconds"] != nil && midWordMargin == nil {
            return .failure(.init(message: "'mid_word_margin_seconds' must be a finite number."))
        }

        let options = TimelineValidator.Options(
            flashGapMaxSeconds: flashGapMax ?? 0.15,
            minClipDurationSeconds: minClipDur ?? 0.3,
            midWordMarginSeconds: midWordMargin ?? 0.025
        )

        let x0 = timeline.frame.maxX
        let sw = Timeline.secondWidth
        let snapshots: [TimelineValidator.ClipSnapshot] = attachedClips(to: timeline).map { clip in
            let tlStart = Double((clip.frame.minX - x0) / sw)
            let tlEnd = tlStart + clip.duration
            let hasAudibleAudio = clip.audio != nil
                && clip.audioGainDB > SubtitleResolver.muteThresholdDB
                && (clip.audibleRange.map { $0.upperBound - $0.lowerBound > 1e-4 } ?? false)
            return TimelineValidator.ClipSnapshot(
                id: clip.id,
                name: clip.name,
                kind: clip.kind,
                layer: inferLayer(of: clip, on: timeline),
                order: clip.frame.minY,
                timelineStart: tlStart,
                timelineEnd: tlEnd,
                sourceStart: clip.sourceStart,
                duration: clip.duration,
                hasAudibleAudio: hasAudibleAudio,
                subtitles: clip.subtitles,
                audioURLPath: clip.audio?.url.standardizedFileURL.path
            )
        }

        let report = TimelineValidator.validate(
            timelineID: timeline.id,
            timelineName: timeline.name,
            fps: ProjectSettings.shared.frameRate.fps,
            clips: snapshots,
            options: options
        )
        return .success(report)
    }

    private func mcpRenderTimelineSheet(_ args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let timeline: CanvasItem
        switch resolveTimelineBlock(args) {
        case .success(let block): timeline = block
        case .failure(let err): return .failure(err)
        }

        let explicitTimestamps: [Double]?
        switch parseTimestampsArg(args) {
        case .success(let ts): explicitTimestamps = ts
        case .failure(let err): return .failure(err)
        }

        let startArg = doubleArg(args, "start")
        if args["start"] != nil && startArg == nil {
            return .failure(.init(message: "'start' must be a finite number."))
        }
        let durArg = doubleArg(args, "duration")
        if args["duration"] != nil {
            guard let d = durArg, d > 0 else {
                return .failure(.init(message: "'duration' must be a positive number."))
            }
        }

        let frameCount = intArg(args, "frame_count") ?? 12
        let tileWidth = intArg(args, "tile_width") ?? 320
        let columns = intArg(args, "columns") ?? 4
        let showLayerBadges = boolArg(args, "show_layer_badges") ?? true
        let outputPath = args["output_path"] as? String

        let x0 = timeline.frame.maxX
        let sw = Timeline.secondWidth
        let clips = attachedClips(to: timeline).filter { $0.frame.maxX > x0 + 0.01 }
        guard !clips.isEmpty else {
            return .failure(.init(message: "No video attached to Timeline block '\(timeline.name)'."))
        }

        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
        }
        let videoMeta: [TimelineSheetRenderer.VideoClipMeta] = clips.compactMap { clip in
            guard clip.kind == .video else { return nil }
            let tlStart = Double((clip.frame.minX - x0) / sw)
            return TimelineSheetRenderer.VideoClipMeta(
                id: clip.id,
                name: clip.name,
                layer: inferLayer(of: clip, on: timeline),
                order: clip.frame.minY,
                start: tlStart,
                end: tlStart + clip.duration
            )
        }

        do {
            let result = try await TimelineSheetRenderer.renderTimelineSheet(
                timelineID: timeline.id,
                timelineName: timeline.name,
                layers: layers,
                videoMeta: videoMeta,
                fps: ProjectSettings.shared.frameRate.fps,
                start: startArg,
                duration: durArg,
                timestamps: explicitTimestamps,
                frameCount: frameCount,
                tileWidth: tileWidth,
                columns: columns,
                showLayerBadges: showLayerBadges,
                outputPath: outputPath
            )
            return .success(result)
        } catch let err as MCPError {
            return .failure(err)
        } catch {
            return .failure(.init(message: "Failed to render timeline sheet: \(error.localizedDescription)"))
        }
    }

    private func mcpInspectCuts(_ args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let timeline: CanvasItem
        switch resolveTimelineBlock(args) {
        case .success(let block): timeline = block
        case .failure(let err): return .failure(err)
        }

        let startArg = doubleArg(args, "start")
        if args["start"] != nil && startArg == nil {
            return .failure(.init(message: "'start' must be a finite number."))
        }
        let durArg = doubleArg(args, "duration")
        if args["duration"] != nil {
            guard let d = durArg, d > 0 else {
                return .failure(.init(message: "'duration' must be a positive number."))
            }
        }

        let offset = intArg(args, "offset") ?? 0
        let maxCuts = intArg(args, "max_cuts") ?? 12
        let tileWidth = intArg(args, "tile_width") ?? 280
        let pairsPerRow = intArg(args, "pairs_per_row") ?? 2
        let outputPath = args["output_path"] as? String

        let x0 = timeline.frame.maxX
        let sw = Timeline.secondWidth
        let clips = attachedClips(to: timeline).filter { $0.frame.maxX > x0 + 0.01 }
        guard !clips.isEmpty else {
            return .failure(.init(message: "No video attached to Timeline block '\(timeline.name)'."))
        }

        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
        }
        let videoMeta: [TimelineSheetRenderer.VideoClipMeta] = clips.compactMap { clip in
            guard clip.kind == .video else { return nil }
            let tlStart = Double((clip.frame.minX - x0) / sw)
            return TimelineSheetRenderer.VideoClipMeta(
                id: clip.id,
                name: clip.name,
                layer: inferLayer(of: clip, on: timeline),
                order: clip.frame.minY,
                start: tlStart,
                end: tlStart + clip.duration
            )
        }

        do {
            let result = try await TimelineSheetRenderer.inspectCuts(
                timelineID: timeline.id,
                timelineName: timeline.name,
                layers: layers,
                videoMeta: videoMeta,
                fps: ProjectSettings.shared.frameRate.fps,
                start: startArg,
                duration: durArg,
                offset: offset,
                maxCuts: maxCuts,
                tileWidth: tileWidth,
                pairsPerRow: pairsPerRow,
                outputPath: outputPath
            )
            return .success(result)
        } catch let err as MCPError {
            return .failure(err)
        } catch {
            return .failure(.init(message: "Failed to inspect timeline cuts: \(error.localizedDescription)"))
        }
    }

    // MARK: - Audio & Scene Analysis Helpers (MCP)

    private func mcpAnalyzeAudio(_ args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let audioURL: URL
        var targetClip: CanvasItem? = nil
        var clipAudioStart: Double = 0
        var clipAudioDuration: Double? = nil
        var ownerBlock: CanvasItem? = nil
        var ownerLayer: Int? = nil
        var clipTimelineStart: Double? = nil
        var timelineOffset: Double? = nil

        if let idStr = args["id"] as? String, !idStr.isEmpty {
            guard let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), !clip.isTimeline else {
                return .failure(.init(message: "Clip not found: \(idStr)"))
            }
            guard clip.state == .ready else {
                return .failure(.init(message: "Clip is not ready."))
            }
            guard let linked = clip.audio else {
                return .failure(.init(message: "Clip has no linked audio track."))
            }
            let a0 = max(0.0, linked.rangeStart - linked.zero)
            let a1 = min(clip.duration, linked.rangeEnd - linked.zero)
            guard a1 > a0 + 1e-4 else {
                return .failure(.init(message: "Clip has no audible audio in its current trimmed range."))
            }
            targetClip = clip
            audioURL = linked.url
            clipAudioStart = linked.zero + a0
            clipAudioDuration = a1 - a0
            if let block = ownerTimeline(of: clip) {
                let tlStart = Double((clip.frame.minX - block.frame.maxX) / Timeline.secondWidth)
                ownerBlock = block
                ownerLayer = inferLayer(of: clip, on: block)
                clipTimelineStart = tlStart
                timelineOffset = tlStart - linked.zero
            }
        } else if let path = args["path"] as? String, !path.isEmpty {
            audioURL = URL(fileURLWithPath: path)
        } else {
            return .failure(.init(message: "Provide a clip 'id' or a file 'path'."))
        }

        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return .failure(.init(message: "File not found: \(audioURL.path)"))
        }

        func validatedDouble(_ key: String) -> Result<Double?, MCPError> {
            guard let raw = args[key], !(raw is NSNull) else { return .success(nil) }
            guard let val = doubleArg(args, key) else {
                return .failure(.init(message: "'\(key)' must be a finite number."))
            }
            return .success(val)
        }

        let startArg: Double?
        let durArg: Double?
        let silenceThresholdArg: Double?
        let minSilenceArg: Double?
        let minSpeechArg: Double?
        let windowMsArg: Double?

        switch validatedDouble("start") {
        case .success(let v): startArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("duration") {
        case .success(let v):
            if let d = v, d <= 0 {
                return .failure(.init(message: "'duration' must be a positive number."))
            }
            durArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("silence_threshold_db") {
        case .success(let v): silenceThresholdArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("min_silence_duration") {
        case .success(let v): minSilenceArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("min_speech_duration") {
        case .success(let v): minSpeechArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("window_ms") {
        case .success(let v): windowMsArg = v
        case .failure(let e): return .failure(e)
        }

        let detectBeats = boolArg(args, "detect_beats") ?? false
        let includeEnvelope = boolArg(args, "include_envelope") ?? false

        let resolvedStart: Double
        let resolvedDuration: Double?
        if targetClip != nil {
            resolvedStart = startArg ?? clipAudioStart
            if let d = durArg {
                resolvedDuration = d
            } else if startArg != nil {
                if let cd = clipAudioDuration, resolvedStart < clipAudioStart + cd {
                    resolvedDuration = max(0.05, (clipAudioStart + cd) - resolvedStart)
                } else {
                    resolvedDuration = nil
                }
            } else {
                resolvedDuration = clipAudioDuration
            }
        } else {
            resolvedStart = startArg ?? 0
            resolvedDuration = durArg
        }

        var options = AudioAnalyzer.Options()
        options.start = resolvedStart
        options.duration = resolvedDuration
        if let v = silenceThresholdArg { options.silenceThresholdDB = v }
        if let v = minSilenceArg { options.minSilenceDuration = v }
        if let v = minSpeechArg { options.minSpeechDuration = v }
        if let v = windowMsArg { options.windowMs = v }
        options.detectBeats = detectBeats
        options.includeEnvelope = includeEnvelope

        do {
            let out = try await AudioAnalyzer.analyze(url: audioURL, options: options)

            let speechPayload: [[String: Any]] = out.speechIntervals.map { iv in
                var d: [String: Any] = [
                    "start": iv.start,
                    "end": iv.end,
                    "duration": iv.duration,
                    "mean_db": iv.meanDB,
                    "peak_db": iv.peakDB,
                ]
                if let offset = timelineOffset {
                    d["timeline_start"] = round3(iv.start + offset)
                    d["timeline_end"] = round3(iv.end + offset)
                }
                return d
            }

            let silencePayload: [[String: Any]] = out.silenceIntervals.map { iv in
                var d: [String: Any] = [
                    "start": iv.start,
                    "end": iv.end,
                    "duration": iv.duration,
                    "mean_db": iv.meanDB,
                ]
                if let offset = timelineOffset {
                    d["timeline_start"] = round3(iv.start + offset)
                    d["timeline_end"] = round3(iv.end + offset)
                }
                return d
            }

            let totalSpeech = round3(out.speechIntervals.reduce(0.0) { $0 + $1.duration })
            let totalSilence = round3(out.silenceIntervals.reduce(0.0) { $0 + $1.duration })

            var result: [String: Any] = [
                "audio_url": audioURL.path,
                "source_start": out.sourceStart,
                "duration": out.duration,
                "sample_rate": out.sampleRate,
                "mean_db": out.meanDB,
                "peak_db": out.peakDB,
                "noise_floor_db": out.noiseFloorDB,
                "silence_ratio": out.silenceRatio,
                "speech_intervals": speechPayload,
                "silence_intervals": silencePayload,
                "summary": [
                    "speech_interval_count": out.speechIntervals.count,
                    "silence_interval_count": out.silenceIntervals.count,
                    "total_speech_seconds": totalSpeech,
                    "total_silence_seconds": totalSilence,
                ],
            ]

            if let clip = targetClip {
                result["clip_id"] = clip.id.uuidString
                result["clip_name"] = clip.name
            }
            if let block = ownerBlock, let layer = ownerLayer, let ts = clipTimelineStart {
                result["timeline_id"] = block.id.uuidString
                result["layer"] = layer
                result["timeline_start_seconds"] = round3(ts)
            }

            if detectBeats {
                let beatsPayload: [[String: Any]] = (out.beats ?? []).map { t in
                    var d: [String: Any] = ["time": t]
                    if let offset = timelineOffset {
                        d["timeline_time"] = round3(t + offset)
                    }
                    return d
                }
                let peaksPayload: [[String: Any]] = (out.peaks ?? []).map { p in
                    var d: [String: Any] = ["time": p.time, "db": p.db]
                    if let offset = timelineOffset {
                        d["timeline_time"] = round3(p.time + offset)
                    }
                    return d
                }
                result["beats"] = beatsPayload
                result["estimated_bpm"] = out.estimatedBPM ?? NSNull()
                result["peaks"] = peaksPayload
            }

            if includeEnvelope {
                let envPayload: [[String: Any]] = (out.envelope ?? []).map { e in
                    var d: [String: Any] = [
                        "time": e.time,
                        "rms_db": e.rmsDB,
                        "peak_db": e.peakDB,
                    ]
                    if let offset = timelineOffset {
                        d["timeline_time"] = round3(e.time + offset)
                    }
                    return d
                }
                result["envelope"] = envPayload
            }

            return .success(result)
        } catch is CancellationError {
            return .failure(.init(message: "Audio analysis cancelled."))
        } catch let err as MCPError {
            return .failure(err)
        } catch {
            return .failure(.init(message: "Audio analysis failed: \(error.localizedDescription)"))
        }
    }

    private func mcpDetectScenes(_ args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let videoURL: URL
        var targetClip: CanvasItem? = nil
        var clipStart: Double = 0
        var clipDuration: Double? = nil
        var ownerBlock: CanvasItem? = nil
        var ownerLayer: Int? = nil
        var clipTimelineStart: Double? = nil
        var timelineOffset: Double? = nil

        if let idStr = args["id"] as? String, !idStr.isEmpty {
            guard let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), !clip.isTimeline, clip.kind == .video else {
                return .failure(.init(message: "Video clip not found: \(idStr)"))
            }
            guard clip.state == .ready else {
                return .failure(.init(message: "Video clip is not ready."))
            }
            targetClip = clip
            videoURL = clip.url
            if clip.duration > 0 {
                clipStart = clip.sourceStart
                clipDuration = clip.duration
            }
            if let block = ownerTimeline(of: clip) {
                let tlStart = Double((clip.frame.minX - block.frame.maxX) / Timeline.secondWidth)
                ownerBlock = block
                ownerLayer = inferLayer(of: clip, on: block)
                clipTimelineStart = tlStart
                timelineOffset = tlStart - clip.sourceStart
            }
        } else if let path = args["path"] as? String, !path.isEmpty {
            videoURL = URL(fileURLWithPath: path)
        } else {
            return .failure(.init(message: "Provide a video clip 'id' or a video file 'path'."))
        }

        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            return .failure(.init(message: "File not found: \(videoURL.path)"))
        }

        func validatedDouble(_ key: String) -> Result<Double?, MCPError> {
            guard let raw = args[key], !(raw is NSNull) else { return .success(nil) }
            guard let val = doubleArg(args, key) else {
                return .failure(.init(message: "'\(key)' must be a finite number."))
            }
            return .success(val)
        }

        let startArg: Double?
        let durArg: Double?
        let sampleFPSArg: Double?
        let thresholdArg: Double?
        let minSceneArg: Double?
        let blackLumaArg: Double?
        let blurArg: Double?
        let shakeArg: Double?

        switch validatedDouble("start") {
        case .success(let v): startArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("duration") {
        case .success(let v):
            if let d = v, d <= 0 {
                return .failure(.init(message: "'duration' must be a positive number."))
            }
            durArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("sample_fps") {
        case .success(let v): sampleFPSArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("threshold") {
        case .success(let v): thresholdArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("min_scene_duration") {
        case .success(let v): minSceneArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("black_luma_threshold") {
        case .success(let v): blackLumaArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("blur_threshold") {
        case .success(let v): blurArg = v
        case .failure(let e): return .failure(e)
        }
        switch validatedDouble("shake_threshold") {
        case .success(let v): shakeArg = v
        case .failure(let e): return .failure(e)
        }

        let detectDefects = boolArg(args, "detect_defects") ?? true

        let resolvedStart: Double
        let resolvedDuration: Double?
        if targetClip != nil {
            resolvedStart = startArg ?? clipStart
            if let d = durArg {
                resolvedDuration = d
            } else if startArg != nil {
                if let cd = clipDuration, resolvedStart < clipStart + cd {
                    resolvedDuration = max(0.05, (clipStart + cd) - resolvedStart)
                } else {
                    resolvedDuration = nil
                }
            } else {
                resolvedDuration = clipDuration
            }
        } else {
            resolvedStart = startArg ?? 0
            resolvedDuration = durArg
        }

        var options = SceneDetector.Options()
        options.start = resolvedStart
        options.duration = resolvedDuration
        if let v = sampleFPSArg { options.sampleFPS = v }
        if let v = thresholdArg { options.threshold = v }
        if let v = minSceneArg { options.minSceneDuration = v }
        options.detectDefects = detectDefects
        if let v = blackLumaArg { options.blackLumaThreshold = v }
        if let v = blurArg { options.blurThreshold = v }
        if let v = shakeArg { options.shakeThreshold = v }

        do {
            let out = try await SceneDetector.detect(url: videoURL, options: options)

            func defectDict(_ span: SceneDetector.DefectSpan) -> [String: Any] {
                var d: [String: Any] = [
                    "start": span.start,
                    "end": span.end,
                    "duration": span.duration,
                    "metric": span.metric,
                ]
                if let offset = timelineOffset {
                    d["timeline_start"] = round3(span.start + offset)
                    d["timeline_end"] = round3(span.end + offset)
                }
                return d
            }

            let scenesPayload: [[String: Any]] = out.scenes.map { sc in
                var d: [String: Any] = [
                    "index": sc.index,
                    "start": sc.start,
                    "end": sc.end,
                    "duration": sc.duration,
                    "cut_score": sc.cutScore ?? NSNull(),
                    "mean_luma": sc.meanLuma,
                    "sharpness": sc.sharpness,
                    "stability": sc.stability,
                    "defects": sc.defects,
                ]
                if let offset = timelineOffset {
                    d["timeline_start"] = round3(sc.start + offset)
                    d["timeline_end"] = round3(sc.end + offset)
                }
                return d
            }

            let cutsPayload: [[String: Any]] = out.cuts.map { c in
                var d: [String: Any] = [
                    "time": c.time,
                    "score": c.score,
                ]
                if let offset = timelineOffset {
                    d["timeline_time"] = round3(c.time + offset)
                }
                return d
            }

            let hasDefects = !out.blackFrames.isEmpty || !out.blurrySegments.isEmpty || !out.shakySegments.isEmpty

            var result: [String: Any] = [
                "url": videoURL.path,
                "source_start": out.sourceStart,
                "duration": out.duration,
                "sample_fps": out.sampleFPS,
                "sampled_frames": out.sampledFrames,
                "scenes": scenesPayload,
                "cuts": cutsPayload,
                "defects": [
                    "black_frames": out.blackFrames.map(defectDict),
                    "blurry_segments": out.blurrySegments.map(defectDict),
                    "shaky_segments": out.shakySegments.map(defectDict),
                ],
                "summary": [
                    "scene_count": out.scenes.count,
                    "cut_count": out.cuts.count,
                    "has_defects": hasDefects,
                    "black_span_count": out.blackFrames.count,
                    "blurry_span_count": out.blurrySegments.count,
                    "shaky_span_count": out.shakySegments.count,
                ],
            ]

            if let clip = targetClip {
                result["clip_id"] = clip.id.uuidString
                result["clip_name"] = clip.name
            }
            if let block = ownerBlock, let layer = ownerLayer, let ts = clipTimelineStart {
                result["timeline_id"] = block.id.uuidString
                result["layer"] = layer
                result["timeline_start_seconds"] = round3(ts)
            }

            return .success(result)
        } catch is CancellationError {
            return .failure(.init(message: "Scene detection cancelled."))
        } catch let err as MCPError {
            return .failure(err)
        } catch {
            return .failure(.init(message: "Scene detection failed: \(error.localizedDescription)"))
        }
    }

    // MARK: - Transcript Helpers (MCP)

    private func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }

    private func mcpTranscriptSegment(
        _ seg: TranscriptSegment,
        includeWords: Bool,
        timelineOffset: Double? = nil,
        activeWindow: (start: Double, end: Double)? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "start": round3(seg.start),
            "end": round3(seg.end),
            "text": seg.text,
        ]
        if let offset = timelineOffset {
            dict["timeline_start"] = round3(seg.start + offset)
            dict["timeline_end"] = round3(seg.end + offset)
        }
        if includeWords, let rawWords = seg.words, !rawWords.isEmpty {
            let words: [TranscriptWord]
            if let win = activeWindow {
                words = rawWords.filter { $0.end > win.start && $0.start < win.end }
            } else {
                words = rawWords
            }
            if !words.isEmpty {
                dict["words"] = words.map { w -> [String: Any] in
                    var wd: [String: Any] = [
                        "word": w.word,
                        "start": round3(w.start),
                        "end": round3(w.end),
                    ]
                    if let prob = w.probability {
                        wd["probability"] = round3(prob)
                    }
                    if let offset = timelineOffset {
                        wd["timeline_start"] = round3(w.start + offset)
                        wd["timeline_end"] = round3(w.end + offset)
                    }
                    return wd
                }
            }
        }
        return dict
    }

    private func mcpGetTranscript(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let clipIDStr = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let timelineIDStr = (args["timeline_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if clipIDStr != nil && timelineIDStr != nil {
            return .failure(.init(message: "Provide either 'id' or 'timeline_id', not both."))
        }
        let includeWords = args["include_words"] as? Bool ?? true
        let includeTrimmed = args["include_trimmed"] as? Bool ?? false

        if let idStr = clipIDStr {
            guard let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), !clip.isTimeline else {
                return .failure(.init(message: "Clip not found: \(idStr)"))
            }
            let activeStart = clip.sourceStart
            let activeEnd = clip.sourceStart + clip.duration
            let filteredSegments: [TranscriptSegment]
            if includeTrimmed {
                filteredSegments = clip.subtitles
            } else {
                filteredSegments = clip.subtitles.filter { $0.end > activeStart && $0.start < activeEnd }
            }
            let owner = ownerTimeline(of: clip)
            let tlStart: Double? = owner.map { Double((clip.frame.minX - $0.frame.maxX) / Timeline.secondWidth) }
            let tlOffset: Double? = tlStart.map { $0 - clip.sourceStart }
            let activeWin: (Double, Double)? = includeTrimmed ? nil : (activeStart, activeEnd)

            var result: [String: Any] = [
                "clip_id": clip.id.uuidString,
                "clip_name": clip.name,
                "url": clip.url.path,
                "source_start_seconds": round3(clip.sourceStart),
                "duration_seconds": round3(clip.duration),
                "has_transcript": !clip.subtitles.isEmpty,
                "has_word_timestamps": clip.subtitles.contains { !($0.words?.isEmpty ?? true) },
                "text": filteredSegments.map(\.text).joined(separator: " "),
                "segments": filteredSegments.map {
                    mcpTranscriptSegment($0, includeWords: includeWords, timelineOffset: tlOffset, activeWindow: activeWin)
                },
            ]
            if let block = owner, let ts = tlStart {
                result["timeline_id"] = block.id.uuidString
                result["layer"] = inferLayer(of: clip, on: block)
                result["timeline_start_seconds"] = round3(ts)
            }
            return .success(result)
        }

        if let tlStr = timelineIDStr {
            guard let uuid = UUID(uuidString: tlStr),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline not found: \(tlStr)"))
            }
            let allAttached = attachedClips(to: block)
            let transcribed = allAttached
                .filter { !$0.subtitles.isEmpty && $0.audioGainDB > SubtitleResolver.muteThresholdDB }
                .sorted { a, b in
                    if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
                    return a.frame.minY < b.frame.minY
                }

            var tlSegments: [[String: Any]] = []
            var textParts: [String] = []
            for clip in transcribed {
                let clipTlStart = Double((clip.frame.minX - block.frame.maxX) / Timeline.secondWidth)
                let clipTlEnd = clipTlStart + clip.duration
                let activeStart = clip.sourceStart
                let activeEnd = clip.sourceStart + clip.duration
                let layer = inferLayer(of: clip, on: block)

                for seg in clip.subtitles where seg.end > activeStart && seg.start < activeEnd {
                    let segTlStart = max(clipTlStart, min(clipTlEnd, clipTlStart + (seg.start - activeStart)))
                    let segTlEnd = max(segTlStart, min(clipTlEnd, clipTlStart + (seg.end - activeStart)))
                    var entry: [String: Any] = [
                        "clip_id": clip.id.uuidString,
                        "clip_name": clip.name,
                        "layer": layer,
                        "source_start": round3(seg.start),
                        "source_end": round3(seg.end),
                        "timeline_start": round3(segTlStart),
                        "timeline_end": round3(segTlEnd),
                        "text": seg.text,
                    ]
                    if includeWords, let rawWords = seg.words {
                        let activeWords = rawWords.filter { $0.end > activeStart && $0.start < activeEnd }
                        if !activeWords.isEmpty {
                            entry["words"] = activeWords.map { w -> [String: Any] in
                                let wTlStart = max(clipTlStart, min(clipTlEnd, clipTlStart + (w.start - activeStart)))
                                let wTlEnd = max(wTlStart, min(clipTlEnd, clipTlStart + (w.end - activeStart)))
                                var wd: [String: Any] = [
                                    "word": w.word,
                                    "source_start": round3(w.start),
                                    "source_end": round3(w.end),
                                    "timeline_start": round3(wTlStart),
                                    "timeline_end": round3(wTlEnd),
                                ]
                                if let prob = w.probability {
                                    wd["probability"] = round3(prob)
                                }
                                return wd
                            }
                        }
                    }
                    tlSegments.append(entry)
                    textParts.append(seg.text)
                }
            }
            return .success([
                "timeline_id": block.id.uuidString,
                "timeline_name": block.name,
                "clip_count": allAttached.count,
                "transcribed_clip_count": transcribed.count,
                "text": textParts.joined(separator: " "),
                "segments": tlSegments,
            ])
        }

        // Mode C: canvas-wide transcript index
        let clips = items.filter { !$0.isTimeline }
        var transcribedCount = 0
        let summaries: [[String: Any]] = clips.map { clip in
            let hasTranscript = !clip.subtitles.isEmpty
            if hasTranscript { transcribedCount += 1 }
            let wordsCount = clip.subtitles.reduce(0) { $0 + ($1.words?.count ?? 0) }
            var entry: [String: Any] = [
                "id": clip.id.uuidString,
                "name": clip.name,
                "has_transcript": hasTranscript,
                "segments_count": clip.subtitles.count,
                "words_count": wordsCount,
                "has_word_timestamps": wordsCount > 0,
            ]
            if let block = ownerTimeline(of: clip) {
                entry["timeline_id"] = block.id.uuidString
                entry["layer"] = inferLayer(of: clip, on: block)
            }
            if hasTranscript {
                let activeStart = clip.sourceStart
                let activeEnd = clip.sourceStart + clip.duration
                let activeSegs = clip.subtitles.filter { $0.end > activeStart && $0.start < activeEnd }
                let fullText = (activeSegs.isEmpty ? clip.subtitles : activeSegs).map(\.text).joined(separator: " ")
                entry["preview"] = fullText.count > 120 ? String(fullText.prefix(120)) + "..." : fullText
            }
            return entry
        }
        return .success([
            "total_clips": clips.count,
            "transcribed_clips": transcribedCount,
            "clips": summaries,
        ])
    }

    private func mcpSearchTranscript(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        guard let query = args["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.init(message: "'query' must be a non-empty string."))
        }
        let clipIDStr = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let timelineIDStr = (args["timeline_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if clipIDStr != nil && timelineIDStr != nil {
            return .failure(.init(message: "Provide either 'id' or 'timeline_id', not both."))
        }
        let isRegex = args["regex"] as? Bool ?? false
        let caseSensitive = args["case_sensitive"] as? Bool ?? false
        let includeTrimmed = args["include_trimmed"] as? Bool ?? false
        let maxResults = max(1, min(intArg(args, "max_results") ?? 50, 500))

        var compiledRegex: NSRegularExpression? = nil
        if isRegex {
            let opts: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            do {
                compiledRegex = try NSRegularExpression(pattern: query, options: opts)
            } catch {
                return .failure(.init(message: "Invalid regular expression: \(error.localizedDescription)"))
            }
        }

        let candidates: [CanvasItem]
        if let idStr = clipIDStr {
            guard let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), !clip.isTimeline else {
                return .failure(.init(message: "Clip not found: \(idStr)"))
            }
            candidates = [clip]
        } else if let tlStr = timelineIDStr {
            guard let uuid = UUID(uuidString: tlStr),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline not found: \(tlStr)"))
            }
            candidates = attachedClips(to: block)
        } else {
            candidates = items.filter { !$0.isTimeline }
        }

        struct ScoredMatch {
            let onTimeline: Bool
            let tlStart: Double
            let clipName: String
            let matchStart: Double
            let dict: [String: Any]
        }

        var scored: [ScoredMatch] = []
        let compareOpts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

        for clip in candidates where !clip.subtitles.isEmpty {
            let owner = ownerTimeline(of: clip)
            let clipTlStart: Double? = owner.map { Double((clip.frame.minX - $0.frame.maxX) / Timeline.secondWidth) }
            let layer: Int? = owner.map { inferLayer(of: clip, on: $0) }
            let activeStart = clip.sourceStart
            let activeEnd = clip.sourceStart + clip.duration

            for seg in clip.subtitles {
                let inActiveRange = seg.end > activeStart && seg.start < activeEnd
                if !includeTrimmed && !inActiveRange { continue }

                var matchedSubstrings: [String] = []
                if let rx = compiledRegex {
                    let nsRange = NSRange(seg.text.startIndex..., in: seg.text)
                    for m in rx.matches(in: seg.text, range: nsRange) {
                        if let r = Range(m.range, in: seg.text) {
                            matchedSubstrings.append(String(seg.text[r]))
                        }
                    }
                } else {
                    var searchStart = seg.text.startIndex
                    while searchStart < seg.text.endIndex,
                          let r = seg.text.range(of: query, options: compareOpts, range: searchStart..<seg.text.endIndex) {
                        matchedSubstrings.append(String(seg.text[r]))
                        searchStart = r.upperBound
                    }
                }
                guard !matchedSubstrings.isEmpty else { continue }

                var wordSearchOffset = 0
                for matchedText in matchedSubstrings {
                    var matchStart = seg.start
                    var matchEnd = seg.end
                    var matchedWords: [String]? = nil

                    if let words = seg.words, !words.isEmpty,
                       let span = pinpointWordSpan(
                           in: words,
                           startingAt: wordSearchOffset,
                           matchedText: matchedText,
                           caseSensitive: caseSensitive
                       ) {
                        matchStart = span.start
                        matchEnd = span.end
                        matchedWords = span.words
                        wordSearchOffset = span.nextIndex
                    }

                    var dict: [String: Any] = [
                        "clip_id": clip.id.uuidString,
                        "clip_name": clip.name,
                        "segment_text": seg.text,
                        "segment_start": round3(seg.start),
                        "segment_end": round3(seg.end),
                        "match_start": round3(matchStart),
                        "match_end": round3(matchEnd),
                        "in_active_range": inActiveRange,
                    ]
                    if let mw = matchedWords {
                        dict["matched_words"] = mw
                    }
                    var sortTlStart = Double.greatestFiniteMagnitude
                    if let block = owner, let cts = clipTlStart, let l = layer {
                        let tlMatchStart = cts + (matchStart - clip.sourceStart)
                        let tlMatchEnd = cts + (matchEnd - clip.sourceStart)
                        dict["timeline_id"] = block.id.uuidString
                        dict["layer"] = l
                        dict["timeline_match_start"] = round3(tlMatchStart)
                        dict["timeline_match_end"] = round3(tlMatchEnd)
                        sortTlStart = tlMatchStart
                    }
                    scored.append(ScoredMatch(
                        onTimeline: owner != nil,
                        tlStart: sortTlStart,
                        clipName: clip.name,
                        matchStart: matchStart,
                        dict: dict
                    ))
                }
            }
        }

        scored.sort { a, b in
            if a.onTimeline != b.onTimeline { return a.onTimeline }
            if a.onTimeline && a.tlStart != b.tlStart { return a.tlStart < b.tlStart }
            if a.clipName != b.clipName { return a.clipName.localizedStandardCompare(b.clipName) == .orderedAscending }
            return a.matchStart < b.matchStart
        }

        let truncated = scored.count > maxResults
        let matches = scored.prefix(maxResults).map(\.dict)
        return .success([
            "query": query,
            "match_count": matches.count,
            "truncated": truncated,
            "matches": matches,
        ])
    }

    private func pinpointWordSpan(
        in words: [TranscriptWord],
        startingAt offset: Int,
        matchedText: String,
        caseSensitive: Bool
    ) -> (start: Double, end: Double, words: [String], nextIndex: Int)? {
        let needle = matchedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let startIdx = min(max(0, offset), words.count)
        guard startIdx < words.count else { return nil }

        let opts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

        func matchInJoined(normalizePunctuation: Bool) -> (start: Double, end: Double, words: [String], nextIndex: Int)? {
            func norm(_ s: String) -> String {
                guard normalizePunctuation else { return s }
                let stripped = s.components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                return stripped
            }
            let target = norm(needle)
            guard !target.isEmpty else { return nil }

            var joined = ""
            var spans: [(idx: Int, range: Range<String.Index>)] = []
            for i in startIdx..<words.count {
                let piece = norm(words[i].word)
                guard !piece.isEmpty else { continue }
                if !joined.isEmpty { joined.append(" ") }
                let lo = joined.endIndex
                joined.append(piece)
                let hi = joined.endIndex
                spans.append((i, lo..<hi))
            }
            guard let found = joined.range(of: target, options: opts) else { return nil }
            let overlapping = spans.filter { $0.range.overlaps(found) }
            guard let first = overlapping.first?.idx, let last = overlapping.last?.idx else { return nil }
            return (
                start: words[first].start,
                end: words[last].end,
                words: words[first...last].map(\.word),
                nextIndex: last + 1
            )
        }

        return matchInJoined(normalizePunctuation: false) ?? matchInJoined(normalizePunctuation: true)
    }

    private struct MCPTimelineLookup {
        let attachedByTimeline: [UUID: [CanvasItem]]
        let ownerByItem: [UUID: CanvasItem]
    }

    private func buildMCPTimelineLookup() -> MCPTimelineLookup {
        var attachedByTimeline: [UUID: [CanvasItem]] = [:]
        var ownerByItem: [UUID: CanvasItem] = [:]
        for block in items where block.isTimeline {
            let attached = attachedClips(to: block)
            attachedByTimeline[block.id] = attached
            for clip in attached where ownerByItem[clip.id] == nil {
                ownerByItem[clip.id] = block
            }
        }
        return MCPTimelineLookup(attachedByTimeline: attachedByTimeline, ownerByItem: ownerByItem)
    }

    func mcpItem(_ item: CanvasItem) -> [String: Any] {
        mcpItem(item, lookup: nil)
    }

    private func mcpItem(_ item: CanvasItem, lookup: MCPTimelineLookup?) -> [String: Any] {
        let kind: String
        if item.isTimeline { kind = "timeline" }
        else if item.isAudio { kind = "audio" }
        else { kind = "video" }

        let state: String
        switch item.state {
        case .loading: state = "loading"
        case .ready: state = "ready"
        case .failed: state = "failed"
        case .block: state = "block"
        }

        var dict: [String: Any] = [
            "id": item.id.uuidString,
            "kind": kind,
            "name": item.name,
            "state": state,
            "frame": [
                "x": Double(item.frame.minX),
                "y": Double(item.frame.minY),
                "width": Double(item.frame.width),
                "height": Double(item.frame.height),
                "max_x": Double(item.frame.maxX),
                "max_y": Double(item.frame.maxY),
            ],
        ]
        if !item.isTimeline {
            dict["url"] = item.url.path
            dict["source_start_seconds"] = item.sourceStart
            dict["duration_seconds"] = item.duration
            dict["file_duration_seconds"] = item.fileDuration
            dict["aspect"] = Double(item.aspect)
            dict["has_audio"] = item.audibleRange != nil
            if abs(item.audioGainDB) > 1e-4 {
                dict["audio_gain_db"] = round3(item.audioGainDB)
            }
            if let fadeIn = item.audioFadeInSeconds {
                dict["audio_fade_in_seconds"] = round3(fadeIn)
            }
            if let fadeOut = item.audioFadeOutSeconds {
                dict["audio_fade_out_seconds"] = round3(fadeOut)
            }
            dict["subtitles_count"] = item.subtitles.count
            let owner = lookup != nil ? lookup!.ownerByItem[item.id] : ownerTimeline(of: item)
            if let block = owner {
                dict["timeline_id"] = block.id.uuidString
                dict["layer"] = inferLayer(of: item, on: block)
                dict["timeline_start_seconds"] = Double((item.frame.minX - block.frame.maxX) / Timeline.secondWidth)
            }
            if let note = item.note, !note.isEmpty {
                dict["note"] = note
            }
            let activeMarkers = item.markers
                .filter { $0.time >= item.sourceStart - 0.005 && $0.time <= item.sourceStart + item.duration + 0.005 }
                .sorted { $0.time < $1.time }
            if !activeMarkers.isEmpty {
                dict["markers"] = activeMarkers.map { mcpMarker($0, on: item, owner: .some(owner)) }
                dict["marker_count"] = activeMarkers.count
            }
        } else {
            let x0 = item.frame.maxX
            let rawAttached = lookup?.attachedByTimeline[item.id] ?? attachedClips(to: item)
            let attached = rawAttached.filter { $0.frame.maxX > x0 + 0.01 }
            let total = attached.map { Double(($0.frame.maxX - x0) / Timeline.secondWidth) }.max() ?? 0
            dict["attached_clip_ids"] = attached.map { $0.id.uuidString }
            dict["total_duration_seconds"] = total
        }
        return dict
    }

    private func mcpState() -> [String: Any] {
        let settings = ProjectSettings.shared
        let lookup = buildMCPTimelineLookup()
        var dict: [String: Any] = [
            "project_path": currentProjectURL?.path ?? NSNull(),
            "is_document_edited": window?.isDocumentEdited ?? false,
            "settings": [
                "frame_rate": settings.frameRate.title,
                "fps": settings.frameRate.fps,
                "hide_clip_names": settings.hideClipNames,
                "show_subtitles": settings.showSubtitles,
                "audio_crossfade_frames": settings.audioCrossfadeFrames,
                "second_width_world_units": Double(Timeline.secondWidth),
            ],
            "camera": [
                "scale": Double(scale),
                "offset_x": Double(offset.x),
                "offset_y": Double(offset.y),
            ],
            "items": items.map { mcpItem($0, lookup: lookup) },
            "groups": groups.map { mcpGroup($0) },
            "selection": selection.map(\.uuidString).sorted(),
            "can_undo": window?.undoManager?.canUndo ?? false,
            "can_redo": window?.undoManager?.canRedo ?? false,
        ]
        if let ph = playhead {
            dict["playhead"] = ["item_id": ph.itemID.uuidString, "time_seconds": ph.time]
        }
        return dict
    }

    // MARK: - Markers, Notes, Groups, Camera Focus & Selection Context (MCP)

    private func mcpGroup(_ g: CanvasGroup) -> [String: Any] {
        let colorName = Self.groupPalette[min(max(0, g.colorIndex), Self.groupPalette.count - 1)].name.lowercased()
        var dict: [String: Any] = [
            "id": g.id.uuidString,
            "name": g.name,
            "color": colorName,
            "color_index": g.colorIndex,
            "members": g.members.map(\.uuidString).sorted(),
        ]
        if let note = g.note, !note.isEmpty {
            dict["note"] = note
        }
        return dict
    }

    private func mcpMarker(_ m: ClipMarker, on clip: CanvasItem, owner: CanvasItem?? = nil) -> [String: Any] {
        let clipTime = m.time - clip.sourceStart
        var dict: [String: Any] = [
            "id": m.id.uuidString,
            "time": round3(m.time),
            "clip_time": round3(clipTime),
            "label": m.label,
            "color": m.color,
        ]
        if let note = m.note, !note.isEmpty {
            dict["note"] = note
        }
        let block: CanvasItem? = owner ?? ownerTimeline(of: clip)
        if let block {
            let tlStart = Double((clip.frame.minX - block.frame.maxX) / Timeline.secondWidth)
            dict["timeline_time"] = round3(tlStart + clipTime)
        }
        return dict
    }

    private func mcpAddMarker(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        guard let idStr = args["id"] as? String,
              let uuid = UUID(uuidString: idStr),
              let clip = item(with: uuid), !clip.isTimeline else {
            return .failure(.init(message: "Clip not found: \(args["id"] ?? "nil")"))
        }
        guard clip.state == .ready else {
            return .failure(.init(message: "Clip is not ready yet: \(clip.name)"))
        }
        guard let rawTime = doubleArg(args, "time") else {
            return .failure(.init(message: "Parameter 'time' must be a finite number."))
        }
        let timeSpace = (args["time_space"] as? String)?.lowercased() ?? "source"
        guard timeSpace == "source" || timeSpace == "clip" else {
            return .failure(.init(message: "Invalid 'time_space': \(timeSpace). Use 'source' or 'clip'."))
        }
        guard let rawLabel = args["label"] as? String else {
            return .failure(.init(message: "Parameter 'label' must be a non-empty string."))
        }
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else {
            return .failure(.init(message: "Parameter 'label' must be a non-empty string."))
        }

        let sourceTime = timeSpace == "clip" ? clip.sourceStart + rawTime : rawTime
        guard sourceTime >= 0 && sourceTime <= clip.fileDuration + 0.05 else {
            return .failure(.init(message: "Marker time \(round3(sourceTime))s is outside the clip's source file duration [0, \(round3(clip.fileDuration))s]."))
        }
        let clampedSourceTime = min(max(0, sourceTime), clip.fileDuration)

        let validColors = Self.groupPalette.map { $0.name.lowercased() }.joined(separator: ", ")
        let colorName: String
        if let rawColor = args["color"] as? String {
            guard let idx = Self.groupColorIndex(for: rawColor) else {
                return .failure(.init(message: "Unknown marker color '\(rawColor)'. Valid colors: \(validColors)."))
            }
            colorName = Self.groupPalette[idx].name.lowercased()
        } else if args["color"] != nil && !(args["color"] is NSNull) {
            return .failure(.init(message: "Parameter 'color' must be a color name string. Valid colors: \(validColors)."))
        } else {
            colorName = "yellow"
        }

        let cleanNote: String? = (args["note"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let before = snapshot()
        let marker = ClipMarker(time: clampedSourceTime, label: label, note: cleanNote, color: colorName)
        clip.markers.append(marker)
        clip.markers.sort { $0.time < $1.time }
        recordUndo(before, name: "Add Marker")
        noAnimation { updateOverlay() }

        return .success([
            "clip_id": clip.id.uuidString,
            "marker": mcpMarker(marker, on: clip),
            "marker_count": clip.markers.count,
        ])
    }

    private func mcpRemoveMarker(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let markerIDStr = (args["marker_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let clipIDStr = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let clearAll = boolArg(args, "clear_all") ?? false

        if let markerIDStr {
            guard let markerUUID = UUID(uuidString: markerIDStr) else {
                return .failure(.init(message: "Invalid 'marker_id': \(markerIDStr)"))
            }
            let candidates: [CanvasItem]
            if let clipIDStr {
                guard let clipUUID = UUID(uuidString: clipIDStr),
                      let clip = item(with: clipUUID), !clip.isTimeline else {
                    return .failure(.init(message: "Clip not found: \(clipIDStr)"))
                }
                candidates = [clip]
            } else {
                candidates = items.filter { !$0.isTimeline }
            }

            guard let targetClip = candidates.first(where: { c in c.markers.contains { $0.id == markerUUID } }) else {
                return .failure(.init(message: "Marker not found: \(markerIDStr)"))
            }
            let before = snapshot()
            let prevCount = targetClip.markers.count
            targetClip.markers.removeAll { $0.id == markerUUID }
            let removed = prevCount - targetClip.markers.count
            if removed > 0 {
                recordUndo(before, name: "Remove Marker")
                noAnimation { updateOverlay() }
            }
            return .success([
                "removed_count": removed,
                "clip_id": targetClip.id.uuidString,
            ])
        }

        if clearAll {
            guard let clipIDStr,
                  let clipUUID = UUID(uuidString: clipIDStr),
                  let clip = item(with: clipUUID), !clip.isTimeline else {
                return .failure(.init(message: "Parameter 'id' (clip UUID) is required when 'clear_all' is true."))
            }
            let removed = clip.markers.count
            if removed > 0 {
                let before = snapshot()
                clip.markers.removeAll()
                recordUndo(before, name: "Remove Marker")
                noAnimation { updateOverlay() }
            }
            return .success([
                "removed_count": removed,
                "clip_id": clip.id.uuidString,
            ])
        }

        return .failure(.init(message: "Provide 'marker_id', or 'id' with 'clear_all: true'."))
    }

    private func mcpListMarkers(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let clipIDStr = (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let timelineIDStr = (args["timeline_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if clipIDStr != nil && timelineIDStr != nil {
            return .failure(.init(message: "Provide either 'id' or 'timeline_id', not both."))
        }

        var filterColor: String? = nil
        if let rawColor = args["color"] as? String, !rawColor.isEmpty {
            guard let idx = Self.groupColorIndex(for: rawColor) else {
                let validColors = Self.groupPalette.map { $0.name.lowercased() }.joined(separator: ", ")
                return .failure(.init(message: "Unknown color filter '\(rawColor)'. Valid colors: \(validColors)."))
            }
            filterColor = Self.groupPalette[idx].name.lowercased()
        }
        let includeTrimmed = boolArg(args, "include_trimmed") ?? false

        let lookup = buildMCPTimelineLookup()
        let candidates: [CanvasItem]
        if let clipIDStr {
            guard let uuid = UUID(uuidString: clipIDStr),
                  let clip = item(with: uuid), !clip.isTimeline else {
                return .failure(.init(message: "Clip not found: \(clipIDStr)"))
            }
            candidates = [clip]
        } else if let timelineIDStr {
            guard let uuid = UUID(uuidString: timelineIDStr),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline not found: \(timelineIDStr)"))
            }
            candidates = lookup.attachedByTimeline[block.id] ?? attachedClips(to: block)
        } else {
            candidates = items.filter { !$0.isTimeline }
        }

        struct MarkerEntry {
            let onTimeline: Bool
            let timelineTime: Double
            let clipName: String
            let sourceTime: Double
            let payload: [String: Any]
        }

        var collected: [MarkerEntry] = []
        for clip in candidates {
            let owner = lookup.ownerByItem[clip.id]
            let layer = owner.map { inferLayer(of: clip, on: $0) }
            let tlStart = owner.map { Double((clip.frame.minX - $0.frame.maxX) / Timeline.secondWidth) }

            for m in clip.markers {
                let inActive = m.time >= clip.sourceStart - 0.005 && m.time <= clip.sourceStart + clip.duration + 0.005
                if !includeTrimmed && !inActive { continue }
                if let fc = filterColor, m.color.lowercased() != fc { continue }

                let clipTime = m.time - clip.sourceStart
                var entry: [String: Any] = [
                    "marker_id": m.id.uuidString,
                    "clip_id": clip.id.uuidString,
                    "clip_name": clip.name,
                    "time": round3(m.time),
                    "clip_time": round3(clipTime),
                    "label": m.label,
                    "color": m.color,
                    "in_active_range": inActive,
                ]
                if let note = m.note, !note.isEmpty {
                    entry["note"] = note
                }
                var sortTlTime = 0.0
                if let block = owner, let ts = tlStart, let l = layer {
                    sortTlTime = ts + clipTime
                    entry["timeline_id"] = block.id.uuidString
                    entry["layer"] = l
                    entry["timeline_time"] = round3(sortTlTime)
                }
                collected.append(MarkerEntry(
                    onTimeline: owner != nil,
                    timelineTime: sortTlTime,
                    clipName: clip.name,
                    sourceTime: m.time,
                    payload: entry
                ))
            }
        }

        collected.sort { a, b in
            if a.onTimeline != b.onTimeline { return a.onTimeline }
            if a.onTimeline {
                if a.timelineTime != b.timelineTime { return a.timelineTime < b.timelineTime }
                return a.clipName < b.clipName
            }
            if a.clipName != b.clipName { return a.clipName < b.clipName }
            return a.sourceTime < b.sourceTime
        }

        return .success([
            "count": collected.count,
            "markers": collected.map(\.payload),
        ])
    }

    private func mcpSetClipNote(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        guard let idStr = args["id"] as? String,
              let uuid = UUID(uuidString: idStr),
              let clip = item(with: uuid), !clip.isTimeline else {
            return .failure(.init(message: "Clip not found: \(args["id"] ?? "nil")"))
        }
        let cleanNote: String?
        if let raw = args["note"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            cleanNote = trimmed.isEmpty ? nil : trimmed
        } else {
            cleanNote = nil
        }

        let before = snapshot()
        clip.note = cleanNote
        recordUndo(before, name: "Set Clip Note")
        noAnimation { updateOverlay() }

        return .success([
            "clip_id": clip.id.uuidString,
            "note": clip.note ?? NSNull(),
        ])
    }

    private func mcpSetGroupColor(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        guard let idStr = args["id"] as? String,
              let uuid = UUID(uuidString: idStr),
              let idx = groups.firstIndex(where: { $0.id == uuid }) else {
            return .failure(.init(message: "Group not found: \(args["id"] ?? "nil")"))
        }

        let hasColor = args["color"] != nil && !(args["color"] is NSNull)
        let hasColorIndex = args["color_index"] != nil && !(args["color_index"] is NSNull)
        let hasName = args["name"] != nil && !(args["name"] is NSNull)
        let hasNote = args.keys.contains("note")

        guard hasColor || hasColorIndex || hasName || hasNote else {
            return .failure(.init(message: "Provide at least one of 'color', 'color_index', 'name', or 'note'."))
        }

        var resolvedColorIndex: Int? = nil
        let validColors = Self.groupPalette.map { $0.name.lowercased() }.joined(separator: ", ")
        if hasColor {
            guard let colorStr = args["color"] as? String,
                  let ci = Self.groupColorIndex(for: colorStr) else {
                return .failure(.init(message: "Unknown group color '\(args["color"] ?? "nil")'. Valid colors: \(validColors)."))
            }
            resolvedColorIndex = ci
        } else if hasColorIndex {
            guard let ci = intArg(args, "color_index"), ci >= 0 && ci < Self.groupPalette.count else {
                return .failure(.init(message: "Parameter 'color_index' must be an integer in 0..<\(Self.groupPalette.count)."))
            }
            resolvedColorIndex = ci
        }

        var resolvedName: String? = nil
        if hasName {
            guard let rawName = args["name"] as? String else {
                return .failure(.init(message: "Parameter 'name' must be a non-empty string."))
            }
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(.init(message: "Parameter 'name' must be a non-empty string."))
            }
            resolvedName = trimmed
        }

        let before = snapshot()
        if let ci = resolvedColorIndex {
            groups[idx].colorIndex = ci
        }
        if let newName = resolvedName {
            groups[idx].name = newName
        }
        if hasNote {
            if let rawNote = args["note"] as? String {
                let trimmed = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
                groups[idx].note = trimmed.isEmpty ? nil : trimmed
            } else {
                groups[idx].note = nil
            }
        }
        recordUndo(before, name: "Update Group")
        noAnimation { updateOverlay() }

        return .success(["group": mcpGroup(groups[idx])])
    }

    private func mcpFocusItems(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let rawIDs = args["ids"] as? [String]
        let groupIDStr = (args["group_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let includeAttached = boolArg(args, "include_attached") ?? true
        let padding = min(max(doubleArg(args, "padding") ?? 100, 20), 400)
        let maxScaleArg = min(max(doubleArg(args, "max_scale") ?? 2.0, 0.1), 8.0)
        let animate = boolArg(args, "animate") ?? true

        var targetIDs: Set<UUID> = []

        if let rawIDs {
            for idStr in rawIDs {
                guard let uuid = UUID(uuidString: idStr), let found = item(with: uuid) else {
                    return .failure(.init(message: "Item not found: \(idStr)"))
                }
                targetIDs.insert(found.id)
                if found.isTimeline && includeAttached {
                    for attached in attachedClips(to: found) {
                        targetIDs.insert(attached.id)
                    }
                }
            }
        }

        if let groupIDStr {
            guard let gUUID = UUID(uuidString: groupIDStr),
                  let group = groups.first(where: { $0.id == gUUID }) else {
                return .failure(.init(message: "Group not found: \(groupIDStr)"))
            }
            for memberID in group.members where item(with: memberID) != nil {
                targetIDs.insert(memberID)
            }
        }

        if rawIDs == nil && groupIDStr == nil {
            guard !selection.isEmpty else {
                return .failure(.init(message: "Provide 'ids', 'group_id', or select at least one item on the canvas."))
            }
            targetIDs = selection
        }

        let targetItems = items.filter { targetIDs.contains($0.id) }
        guard let first = targetItems.first else {
            return .failure(.init(message: "No matching items to focus."))
        }

        let union = targetItems.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        let pad = CGFloat(padding)
        let avail = CGSize(width: max(bounds.width - pad * 2, 50), height: max(bounds.height - pad * 2, 50))
        let s = min(max(min(avail.width / max(union.width, 1), avail.height / max(union.height, 1)), minScale), CGFloat(maxScaleArg))
        let center = CGPoint(x: union.midX, y: union.midY)

        if animate {
            animateCamera(toScale: s, center: center, duration: 0.35)
        } else {
            scale = s
            offset = CGPoint(x: bounds.midX - center.x * s, y: bounds.midY - center.y * s)
            applyCamera()
        }

        return .success([
            "focused_count": targetItems.count,
            "target_scale": round3(Double(s)),
            "center": ["x": round3(Double(center.x)), "y": round3(Double(center.y))],
            "animated": animate,
        ])
    }

    private func mcpGetSelectionContext(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let neighborCount = max(0, min(intArg(args, "neighbor_count") ?? 1, 5))
        let includeWords = boolArg(args, "include_words") ?? true

        let selectedItemsList = items.filter { selection.contains($0.id) }
        let selectedItemsPayload: [[String: Any]] = selectedItemsList.map { item in
            var dict = mcpItem(item)
            if !item.isTimeline {
                let activeStart = item.sourceStart
                let activeEnd = item.sourceStart + item.duration
                let activeSegs = item.subtitles.filter { $0.end > activeStart && $0.start < activeEnd }
                let owner = ownerTimeline(of: item)
                let tlOffset: Double? = owner.map { block in
                    let tlStart = Double((item.frame.minX - block.frame.maxX) / Timeline.secondWidth)
                    return tlStart - item.sourceStart
                }
                dict["transcript_text"] = activeSegs.map(\.text).joined(separator: " ")
                dict["transcript_segments"] = activeSegs.map {
                    mcpTranscriptSegment($0, includeWords: includeWords, timelineOffset: tlOffset, activeWindow: (activeStart, activeEnd))
                }
            }
            return dict
        }

        let selectedGroupsPayload = groups
            .filter { !$0.members.isDisjoint(with: selection) }
            .map { mcpGroup($0) }

        let playheadItem: CanvasItem? = playhead.flatMap { item(with: $0.itemID) }
        let playheadPayload: Any
        if let ph = playhead, let pItem = playheadItem {
            let sourceTime = pItem.sourceStart + ph.time
            var phDict: [String: Any] = [
                "item_id": pItem.id.uuidString,
                "item_name": pItem.name,
                "clip_time": round3(ph.time),
                "source_time": round3(sourceTime),
            ]
            if let activeSub = pItem.subtitleText(atClipTime: ph.time) {
                phDict["active_subtitle"] = activeSub
            }
            if let block = ownerTimeline(of: pItem) {
                let tlStart = Double((pItem.frame.minX - block.frame.maxX) / Timeline.secondWidth)
                phDict["timeline_id"] = block.id.uuidString
                phDict["layer"] = inferLayer(of: pItem, on: block)
                phDict["timeline_time"] = round3(tlStart + ph.time)
            }
            let nearby = pItem.markers
                .filter { abs($0.time - sourceTime) <= 2.0 }
                .sorted { $0.time < $1.time }
                .map { mcpMarker($0, on: pItem) }
            phDict["nearby_markers"] = nearby
            playheadPayload = phDict
        } else {
            playheadPayload = NSNull()
        }

        // Infer active timeline
        let inferredTimeline: CanvasItem? = {
            if let selTl = selectedItemsList.first(where: \.isTimeline) { return selTl }
            if let selClip = selectedItemsList.first(where: { !$0.isTimeline }),
               let owner = ownerTimeline(of: selClip) {
                return owner
            }
            if let pItem = playheadItem, !pItem.isTimeline, let owner = ownerTimeline(of: pItem) {
                return owner
            }
            let allTimelines = items.filter(\.isTimeline)
            return allTimelines.count == 1 ? allTimelines[0] : nil
        }()

        let activeTimelinePayload: Any
        if let tl = inferredTimeline {
            let x0 = tl.frame.maxX
            let attached = attachedClips(to: tl).filter { $0.frame.maxX > x0 + 0.01 }
            let total = attached.map { Double(($0.frame.maxX - x0) / Timeline.secondWidth) }.max() ?? 0
            activeTimelinePayload = [
                "timeline_id": tl.id.uuidString,
                "timeline_name": tl.name,
                "clip_count": attached.count,
                "total_duration_seconds": round3(total),
            ]
        } else {
            activeTimelinePayload = NSNull()
        }

        // Anchor clips for neighbors and surrounding transcript
        var anchorClips = selectedItemsList.filter { !$0.isTimeline }
        if anchorClips.isEmpty, let pItem = playheadItem, !pItem.isTimeline {
            anchorClips = [pItem]
        }

        func neighborClipSummary(_ clip: CanvasItem, on block: CanvasItem) -> [String: Any] {
            let tlStart = Double((clip.frame.minX - block.frame.maxX) / Timeline.secondWidth)
            return [
                "id": clip.id.uuidString,
                "name": clip.name,
                "layer": inferLayer(of: clip, on: block),
                "timeline_start_seconds": round3(tlStart),
                "duration_seconds": round3(clip.duration),
            ]
        }

        var contextClipIDs: Set<UUID> = Set(anchorClips.map(\.id))
        var neighborsPayload: [[String: Any]] = []

        for anchor in anchorClips {
            guard let block = ownerTimeline(of: anchor) else { continue }
            let anchorLayer = inferLayer(of: anchor, on: block)
            let x0 = block.frame.maxX
            let aStart = Double((anchor.frame.minX - x0) / Timeline.secondWidth)
            let aEnd = aStart + anchor.duration
            let attached = attachedClips(to: block)

            let sameLayer = attached.filter { $0.id != anchor.id && inferLayer(of: $0, on: block) == anchorLayer }
            let prevClips = Array(
                sameLayer
                    .filter { $0.frame.minX < anchor.frame.minX }
                    .sorted { $0.frame.maxX > $1.frame.maxX }
                    .prefix(neighborCount)
                    .reversed()
            )
            let nextClips = Array(
                sameLayer
                    .filter { $0.frame.minX > anchor.frame.minX }
                    .sorted { $0.frame.minX < $1.frame.minX }
                    .prefix(neighborCount)
            )
            let overlappingOther = attached
                .filter { clip in
                    guard clip.id != anchor.id else { return false }
                    let l = inferLayer(of: clip, on: block)
                    guard l != anchorLayer else { return false }
                    let cStart = Double((clip.frame.minX - x0) / Timeline.secondWidth)
                    let cEnd = cStart + clip.duration
                    return cStart < aEnd - 0.001 && cEnd > aStart + 0.001
                }
                .sorted { a, b in
                    let la = inferLayer(of: a, on: block), lb = inferLayer(of: b, on: block)
                    if la != lb { return la < lb }
                    return a.frame.minX < b.frame.minX
                }

            for c in prevClips { contextClipIDs.insert(c.id) }
            for c in nextClips { contextClipIDs.insert(c.id) }

            neighborsPayload.append([
                "clip_id": anchor.id.uuidString,
                "clip_name": anchor.name,
                "timeline_id": block.id.uuidString,
                "layer": anchorLayer,
                "previous_on_layer": prevClips.map { neighborClipSummary($0, on: block) },
                "next_on_layer": nextClips.map { neighborClipSummary($0, on: block) },
                "overlapping_other_layers": overlappingOther.map { neighborClipSummary($0, on: block) },
            ])
        }

        // Surrounding transcript across anchor clips + their previous/next same-layer neighbors
        let contextClips = items
            .filter { contextClipIDs.contains($0.id) && !$0.subtitles.isEmpty }
            .sorted { a, b in
                if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
                return a.frame.minY < b.frame.minY
            }

        var seenSegKeys: Set<String> = []
        var surroundingTranscript: [[String: Any]] = []

        for clip in contextClips {
            let activeStart = clip.sourceStart
            let activeEnd = clip.sourceStart + clip.duration
            let owner = ownerTimeline(of: clip)
            let layer = owner.map { inferLayer(of: clip, on: $0) }
            let clipTlStart = owner.map { Double((clip.frame.minX - $0.frame.maxX) / Timeline.secondWidth) }
            let clipTlEnd = clipTlStart.map { $0 + clip.duration }
            let isSelected = selection.contains(clip.id)

            for seg in clip.subtitles where seg.end > activeStart && seg.start < activeEnd {
                let dedupKey = "\(clip.id.uuidString)|\(round3(seg.start))|\(round3(seg.end))|\(seg.text)"
                guard seenSegKeys.insert(dedupKey).inserted else { continue }

                var entry: [String: Any] = [
                    "clip_id": clip.id.uuidString,
                    "clip_name": clip.name,
                    "is_selected": isSelected,
                    "source_start": round3(seg.start),
                    "source_end": round3(seg.end),
                    "text": seg.text,
                ]
                if let l = layer {
                    entry["layer"] = l
                }
                if let ts = clipTlStart, let te = clipTlEnd {
                    let segTlStart = max(ts, min(te, ts + (seg.start - activeStart)))
                    let segTlEnd = max(segTlStart, min(te, ts + (seg.end - activeStart)))
                    entry["timeline_start"] = round3(segTlStart)
                    entry["timeline_end"] = round3(segTlEnd)
                }
                if includeWords, let rawWords = seg.words {
                    let activeWords = rawWords.filter { $0.end > activeStart && $0.start < activeEnd }
                    if !activeWords.isEmpty {
                        entry["words"] = activeWords.map { w -> [String: Any] in
                            var wd: [String: Any] = [
                                "word": w.word,
                                "source_start": round3(w.start),
                                "source_end": round3(w.end),
                            ]
                            if let ts = clipTlStart, let te = clipTlEnd {
                                let wTlStart = max(ts, min(te, ts + (w.start - activeStart)))
                                let wTlEnd = max(wTlStart, min(te, ts + (w.end - activeStart)))
                                wd["timeline_start"] = round3(wTlStart)
                                wd["timeline_end"] = round3(wTlEnd)
                            }
                            if let prob = w.probability {
                                wd["probability"] = round3(prob)
                            }
                            return wd
                        }
                    }
                }
                surroundingTranscript.append(entry)
            }
        }

        return .success([
            "selection_count": selection.count,
            "selected_items": selectedItemsPayload,
            "selected_groups": selectedGroupsPayload,
            "playhead": playheadPayload,
            "active_timeline": activeTimelinePayload,
            "neighbors": neighborsPayload,
            "surrounding_transcript": surroundingTranscript,
        ])
    }

    // MARK: - FCPXML Import (DaVinci Resolve / Final Cut Pro)

    func importFCPXMLInteractive(_ url: URL, at anchor: CGPoint) {
        importFCPXMLsInteractive([url], at: anchor, focusOnSuccess: false)
    }

    func importFCPXMLsInteractive(_ urls: [URL], at anchor: CGPoint?, focusOnSuccess: Bool = false) {
        guard !urls.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lastBlockID: UUID?
            var totalImported = 0
            var allMissing: [String] = []
            var missingSeen: Set<String> = []
            var failures: [String] = []

            for url in urls {
                let result = await self.importFCPXML(url, at: anchor, applyFrameRate: true)
                switch result {
                case .success(let info):
                    totalImported += (info["imported_count"] as? Int) ?? 0
                    if let tlDict = info["timeline"] as? [String: Any],
                       let idStr = tlDict["id"] as? String,
                       let id = UUID(uuidString: idStr) {
                        lastBlockID = id
                    }
                    let missing = (info["missing_files"] as? [String]) ?? []
                    for path in missing where missingSeen.insert(path).inserted {
                        allMissing.append(path)
                    }
                case .failure(let err):
                    failures.append("\(url.lastPathComponent): \(err.message)")
                }
            }

            if focusOnSuccess, let blockID = lastBlockID, let block = self.item(with: blockID) {
                let frames = [block.frame] + self.attachedClips(to: block).map(\.frame)
                let union = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
                let pad: CGFloat = 100
                let avail = CGSize(width: max(self.bounds.width - pad * 2, 50),
                                   height: max(self.bounds.height - pad * 2, 50))
                let s = min(max(min(avail.width / union.width, avail.height / union.height), self.minScale), 1)
                self.animateCamera(toScale: s, center: CGPoint(x: union.midX, y: union.midY))
            }

            if !failures.isEmpty, let window = self.window {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Failed to Import FCPXML"
                alert.informativeText = failures.joined(separator: "\n")
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else if !allMissing.isEmpty, let window = self.window {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "FCPXML Imported with Missing Files"
                let preview = allMissing.prefix(6).joined(separator: "\n")
                let tail = allMissing.count > 6 ? "\n…and \(allMissing.count - 6) more" : ""
                alert.informativeText = "Loaded clips: \(totalImported). Missing on disk: \(allMissing.count).\n\n\(preview)\(tail)"
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    func importFCPXML(_ url: URL, at anchor: CGPoint?, applyFrameRate: Bool = true) async -> Result<[String: Any], MCPError> {
        let project: FCPXMLProject
        do {
            project = try FCPXMLImporter.parse(url: url)
        } catch {
            return .failure(.init(message: "Failed to parse FCPXML: \(error.localizedDescription)"))
        }

        let epoch = projectEpoch
        var missingFiles: [String] = []
        var missingSeen: Set<String> = []
        var mediaURLs: [URL] = []
        var mediaURLSeen: Set<String> = []
        var pendingLoad: [(item: CanvasItem, clip: FCPXMLClip)] = []

        for clip in project.clips {
            let path = clip.url.path
            guard FileManager.default.fileExists(atPath: path) else {
                if missingSeen.insert(path).inserted { missingFiles.append(path) }
                continue
            }
            if mediaURLSeen.insert(clip.url.standardizedFileURL.path).inserted {
                mediaURLs.append(clip.url)
            }
            let item = clip.isAudioOnly
                ? CanvasItem(audioFileAt: clip.url, origin: .zero)
                : CanvasItem(url: clip.url, origin: .zero)
            item.trackLayer = clip.lane
            pendingLoad.append((item, clip))
        }

        if !mediaURLs.isEmpty {
            MediaCache.shared.invalidateInMemoryKeys(for: mediaURLs)
            WaveformCache.shared.invalidate(urls: mediaURLs)
        }

        // Load metadata before mutating the canvas or recording Undo so cancellation/epoch changes stay clean.
        var aborted = false
        for entry in pendingLoad {
            if Task.isCancelled || projectEpoch != epoch {
                aborted = true
                break
            }
            await entry.item.load(skipPoster: true)
        }

        guard !aborted, !Task.isCancelled, projectEpoch == epoch else {
            var avGarbage: [AnyObject] = []
            for entry in pendingLoad {
                avGarbage.append(contentsOf: entry.item.prepareForTeardown())
            }
            releaseAVHandlesOffMain(avGarbage)
            return .failure(.init(message: "Operation cancelled."))
        }

        if applyFrameRate, let rate = project.frameRate {
            ProjectSettings.shared.frameRate = rate
        }

        let existingTimelines = items.filter(\.isTimeline)
        var existingBottomY: CGFloat? = nil
        var lowestTimelineX: CGFloat? = nil
        for tl in existingTimelines {
            let attachedMaxY = attachedClips(to: tl).map(\.frame.maxY).max() ?? tl.frame.maxY
            let bottom = max(tl.frame.maxY, tl.trackEnvelopeBottom, tl.timelineBaseY + Timeline.defaultClipHeight * 1.5, attachedMaxY)
            if existingBottomY == nil || bottom > existingBottomY! {
                existingBottomY = bottom
                lowestTimelineX = tl.frame.minX
            }
        }

        let before = snapshot()
        let size = CanvasItem.timelineSize
        let blockOrigin: CGPoint
        if anchor == nil, let baseX = lowestTimelineX, let bottomY = existingBottomY {
            blockOrigin = Timeline.snap(CGPoint(x: baseX, y: bottomY + Timeline.defaultClipHeight))
        } else {
            let center = anchor ?? toWorld(viewCenter)
            blockOrigin = Timeline.snap(CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        }
        let block = CanvasItem(timelineAt: blockOrigin)
        block.title = project.name
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }

        let x0 = block.frame.maxX
        var created: [CanvasItem] = []
        var newIDs: Set<UUID> = [block.id]
        let minDur = 1.0 / ProjectSettings.shared.frameRate.fps

        for entry in pendingLoad {
            let clipX = x0 + Timeline.width(forSeconds: entry.clip.offset)
            entry.item.frame.origin = CGPoint(x: clipX, y: block.timelineBaseY)
            if entry.item.state == .ready {
                let start = max(0, min(entry.clip.sourceStart, max(0, entry.item.fileDuration - minDur)))
                let dur = max(minDur, min(entry.clip.duration, max(minDur, entry.item.fileDuration - start)))
                entry.item.trim(sourceStart: start, duration: dur, minX: clipX)
                entry.item.audioGainDB = entry.clip.audioGainDB
                if entry.clip.isMuted && entry.item.kind == .video {
                    entry.item.audio = nil
                    entry.item.frame.size.height = Timeline.defaultClipHeight
                    entry.item.relayout()
                }
                entry.item.markers = entry.clip.markers.sorted { $0.time < $1.time }
            }
            registry[entry.item.id] = entry.item
            items.append(entry.item)
            created.append(entry.item)
            newIDs.insert(entry.item.id)
            noAnimation { worldLayer.addSublayer(entry.item.layer) }
        }

        // Position all lanes flush using canonical laneYOrigin after final heights are known.
        var placed: [CanvasItem] = []
        let lanes = Set(pendingLoad.map { $0.clip.lane })
        let orderedLanes = [0].filter { lanes.contains($0) }
            + lanes.filter { $0 > 0 }.sorted()
            + lanes.filter { $0 < 0 }.sorted(by: >)
        for lane in orderedLanes {
            for entry in pendingLoad where entry.clip.lane == lane {
                let y = laneYOrigin(for: block, layer: lane, itemHeight: entry.item.frame.height, among: placed)
                entry.item.frame.origin.y = y
                entry.item.trackLayer = lane
                block.expandTrackEnvelope(for: entry.item.frame)
                placed.append(entry.item)
            }
        }

        // Auto-push below existing timelines when anchor is omitted, or when an explicit anchor
        // actually collides with an existing timeline's corridor.
        if let bottomY = existingBottomY {
            let importedTopY = ([block.frame.minY] + placed.map(\.frame.minY)).min() ?? block.frame.minY
            let importedBottomY = ([block.frame.maxY] + placed.map(\.frame.maxY)).max() ?? block.frame.maxY
            let importedMinX = ([block.frame.minX] + placed.map(\.frame.minX)).min() ?? block.frame.minX
            let importedMaxX = ([block.frame.maxX] + placed.map(\.frame.maxX)).max() ?? block.frame.maxX
            let importedRect = CGRect(
                x: importedMinX,
                y: importedTopY,
                width: max(0, importedMaxX - importedMinX),
                height: max(0, importedBottomY - importedTopY)
            )
            let collidesWithExisting = anchor != nil && existingTimelines.contains { tl in
                let attached = attachedClips(to: tl)
                let tlTop = ([tl.frame.minY, tl.timelineBaseY, tl.trackEnvelopeTop] + attached.map(\.frame.minY)).min() ?? tl.frame.minY
                let tlBottom = ([tl.frame.maxY, tl.trackEnvelopeBottom, tl.timelineBaseY + Timeline.defaultClipHeight * 1.5] + attached.map(\.frame.maxY)).max() ?? tl.frame.maxY
                let tlMinX = tl.frame.minX
                let tlMaxX = max(tl.frame.maxX, attached.map(\.frame.maxX).max() ?? tl.frame.maxX)
                let tlRect = CGRect(x: tlMinX, y: tlTop, width: max(0, tlMaxX - tlMinX), height: max(0, tlBottom - tlTop))
                return importedRect.intersects(tlRect)
            }

            if anchor == nil || collidesWithExisting {
                let minAllowedTopY = Timeline.snap(bottomY + Timeline.defaultClipHeight)
                if importedTopY < minAllowedTopY {
                    var deltaY = Timeline.snap(minAllowedTopY - importedTopY)
                    if importedTopY + deltaY < minAllowedTopY {
                        deltaY += Timeline.secondWidth
                    }
                    if abs(deltaY) > 0.001 {
                        noAnimation {
                            block.frame.origin.y += deltaY
                            block.timelineBaseY += deltaY
                            block.trackEnvelopeTop += deltaY
                            block.trackEnvelopeBottom += deltaY
                            for clip in placed {
                                clip.frame.origin.y += deltaY
                            }
                        }
                    }
                }
            }
        }

        recordUndo(before, name: "Import FCPXML")
        selection = newIDs
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()

        return .success([
            "timeline": mcpItem(block),
            "project_name": project.name,
            "frame_rate": project.frameRate?.title ?? ProjectSettings.shared.frameRate.title,
            "total_clips_in_xml": project.clips.count,
            "imported_count": created.count,
            "missing_files": missingFiles,
            "total_duration_seconds": project.totalDuration,
        ])
    }
}
