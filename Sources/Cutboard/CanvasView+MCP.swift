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

    func handleMCPTool(name: String, args: [String: Any]) async -> Result<[String: Any], MCPError> {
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
                let res = await handleMCPTool(name: step.tool, args: step.arguments)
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

            if placementSpec.hasSemanticAnchor {
                // Validate anchor before mutating canvas.
                if case .failure(let err) = resolvePlacement(
                    placementSpec,
                    itemWidth: Timeline.width(forSeconds: 10),
                    itemHeight: Timeline.defaultClipHeight
                ) {
                    return .failure(err)
                }

                let before = snapshot()
                var created: [CanvasItem] = []
                var newIDs: Set<UUID> = []
                for url in urls {
                    let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: .zero) : CanvasItem(url: url, origin: .zero)
                    registry[item.id] = item
                    items.append(item)
                    created.append(item)
                    newIDs.insert(item.id)
                    noAnimation { worldLayer.addSublayer(item.layer) }
                }
                for item in created {
                    await item.load()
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

            recordUndo(snapshot(), name: urls.count == 1 ? "Add Clip" : "Add Clips")
            var created: [CanvasItem] = []
            var newIDs: Set<UUID> = []
            for (i, url) in urls.enumerated() {
                let origin = CGPoint(x: x, y: y0 + CGFloat(i) * (h + gap))
                let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: origin) : CanvasItem(url: url, origin: origin)
                registry[item.id] = item
                items.append(item)
                created.append(item)
                newIDs.insert(item.id)
                noAnimation { worldLayer.addSublayer(item.layer) }
            }
            for item in created {
                await item.load()
                itemDidLoad(item)
            }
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
            let anchor: CGPoint?
            if let x = doubleArg(args, "x") {
                anchor = CGPoint(x: x, y: doubleArg(args, "y") ?? Double(toWorld(viewCenter).y))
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
            noAnimation { worldLayer.insertSublayer(right.layer, above: clip.layer) }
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
            miniPlayer.detach(itemID: clip.id)
            clip.trim(sourceStart: newStart, duration: newDur, minX: newMinX)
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
            selection = Set(existing.map(\.id))
            delete(nil)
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
            let group = groups.last.map { ["id": $0.id.uuidString, "name": $0.name, "members": $0.members.map(\.uuidString).sorted()] }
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
            if let hide = args["hide_clip_names"] as? Bool {
                ProjectSettings.shared.hideClipNames = hide
            }
            if let showSubs = args["show_subtitles"] as? Bool {
                ProjectSettings.shared.showSubtitles = showSubs
            }
            return .success([
                "frame_rate": ProjectSettings.shared.frameRate.title,
                "fps": ProjectSettings.shared.frameRate.fps,
                "hide_clip_names": ProjectSettings.shared.hideClipNames,
                "show_subtitles": ProjectSettings.shared.showSubtitles,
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
                [
                    "id": spec.id,
                    "title": spec.title,
                    "size": spec.sizeLabel,
                    "note": spec.note,
                    "downloaded": mgr.isDownloaded(spec.id),
                    "selected": mgr.selectedModelID == spec.id,
                ]
            }
            return .success([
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
            do {
                let folder = try await mgr.download(modelID: targetID)
                if shouldSelect, WhisperModelSpec.all.contains(where: { $0.id == targetID }) {
                    mgr.selectedModelID = targetID
                }
                return .success([
                    "model_id": targetID,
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
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline else {
                    return .failure(.init(message: "Clip not found: \(idStr)"))
                }
                targetClip = clip
                url = clip.url
                if clip.state == .ready, clip.duration > 0 {
                    startSec = clip.sourceStart
                    durSec = clip.duration
                }
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Provide a clip 'id' or a file 'path'."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "File not found: \(url.path)"))
            }
            let language = args["language"] as? String
            let modelID = args["model_id"] as? String
            let autoDownload = args["auto_download"] as? Bool ?? false
            do {
                let out = try await WhisperModelManager.shared.transcribe(
                    url: url,
                    start: startSec,
                    duration: durSec,
                    language: language,
                    modelID: modelID,
                    autoDownload: autoDownload
                )
                let before = snapshot()
                applySubtitles(out.segments, to: targetClip, matchingURL: targetClip == nil ? url : nil)
                if before != snapshot() {
                    recordUndo(before, name: "Transcribe")
                }
                return .success([
                    "model": out.model,
                    "language": out.language,
                    "text": out.text,
                    "subtitles_applied": true,
                    "segments": out.segments.map { ["start": $0.start, "end": $0.end, "text": $0.text] },
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Transcription failed: \(error.localizedDescription)"))
            }

        case "render_contact_sheet":
            let url: URL
            var startSec: Double = 0
            var durSec: Double? = nil
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline, clip.kind == .video else {
                    return .failure(.init(message: "Video clip not found: \(idStr)"))
                }
                url = clip.url
                if clip.state == .ready, clip.duration > 0 {
                    startSec = clip.sourceStart
                    durSec = clip.duration
                }
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Provide a video clip 'id' or a video file 'path'."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "File not found: \(url.path)"))
            }
            let frameCount = (args["frame_count"] as? Int) ?? (args["frame_count"] as? Double).map(Int.init) ?? 6
            let tileWidth = (args["tile_width"] as? Int) ?? (args["tile_width"] as? Double).map(Int.init) ?? 320
            let columns = (args["columns"] as? Int) ?? (args["columns"] as? Double).map(Int.init) ?? 3
            let outputPath = args["output_path"] as? String
            do {
                let out = try await ContactSheetRenderer.render(
                    url: url,
                    start: startSec,
                    duration: durSec,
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
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Failed to render contact sheet: \(error.localizedDescription)"))
            }

        case "zoom_to_fit":
            zoomToFit(nil)
            return .success(["scale": Double(scale), "offset": ["x": Double(offset.x), "y": Double(offset.y)]])

        default:
            return .failure(.init(message: "Unknown tool: \(name)"))
        }
    }

    func mcpItem(_ item: CanvasItem) -> [String: Any] {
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
            dict["subtitles_count"] = item.subtitles.count
            if let block = ownerTimeline(of: item) {
                dict["timeline_id"] = block.id.uuidString
                dict["layer"] = inferLayer(of: item, on: block)
                dict["timeline_start_seconds"] = Double((item.frame.minX - block.frame.maxX) / Timeline.secondWidth)
            }
        } else {
            let x0 = item.frame.maxX
            let attached = attachedClips(to: item).filter { $0.frame.maxX > x0 + 0.01 }
            let total = attached.map { Double(($0.frame.maxX - x0) / Timeline.secondWidth) }.max() ?? 0
            dict["attached_clip_ids"] = attached.map { $0.id.uuidString }
            dict["total_duration_seconds"] = total
        }
        return dict
    }

    private func mcpState() -> [String: Any] {
        let settings = ProjectSettings.shared
        var dict: [String: Any] = [
            "project_path": currentProjectURL?.path ?? NSNull(),
            "is_document_edited": window?.isDocumentEdited ?? false,
            "settings": [
                "frame_rate": settings.frameRate.title,
                "fps": settings.frameRate.fps,
                "hide_clip_names": settings.hideClipNames,
                "show_subtitles": settings.showSubtitles,
                "second_width_world_units": Double(Timeline.secondWidth),
            ],
            "camera": [
                "scale": Double(scale),
                "offset_x": Double(offset.x),
                "offset_y": Double(offset.y),
            ],
            "items": items.map { mcpItem($0) },
            "groups": groups.map {
                [
                    "id": $0.id.uuidString,
                    "name": $0.name,
                    "color_index": $0.colorIndex,
                    "members": $0.members.map(\.uuidString).sorted(),
                ]
            },
            "selection": selection.map(\.uuidString).sorted(),
            "can_undo": window?.undoManager?.canUndo ?? false,
            "can_redo": window?.undoManager?.canRedo ?? false,
        ]
        if let ph = playhead {
            dict["playhead"] = ["item_id": ph.itemID.uuidString, "time_seconds": ph.time]
        }
        return dict
    }

    // MARK: - FCPXML Import (DaVinci Resolve / Final Cut Pro)

    func importFCPXMLInteractive(_ url: URL, at anchor: CGPoint) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.importFCPXML(url, at: anchor, applyFrameRate: true)
            switch result {
            case .success(let info):
                let missing = (info["missing_files"] as? [String]) ?? []
                if !missing.isEmpty, let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "FCPXML Imported with Missing Files"
                    let imported = info["imported_count"] as? Int ?? 0
                    let preview = missing.prefix(6).joined(separator: "\n")
                    let tail = missing.count > 6 ? "\n…and \(missing.count - 6) more" : ""
                    alert.informativeText = "Loaded clips: \(imported). Missing on disk: \(missing.count).\n\n\(preview)\(tail)"
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            case .failure(let err):
                if let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Failed to Import FCPXML"
                    alert.informativeText = err.message
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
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

        if applyFrameRate, let rate = project.frameRate {
            ProjectSettings.shared.frameRate = rate
        }

        let size = CanvasItem.timelineSize
        let center = anchor ?? toWorld(viewCenter)
        recordUndo(snapshot(), name: "Import FCPXML")

        let blockOrigin = Timeline.snap(CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        let block = CanvasItem(timelineAt: blockOrigin)
        block.title = project.name
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }

        let x0 = block.frame.maxX
        var created: [CanvasItem] = []
        var missingFiles: [String] = []
        var missingSeen: Set<String> = []
        var newIDs: Set<UUID> = [block.id]

        var pendingLoad: [(item: CanvasItem, clip: FCPXMLClip, clipX: CGFloat)] = []
        for clip in project.clips {
            let path = clip.url.path
            guard FileManager.default.fileExists(atPath: path) else {
                if missingSeen.insert(path).inserted { missingFiles.append(path) }
                continue
            }

            let clipX = x0 + Timeline.width(forSeconds: clip.offset)
            let origin = CGPoint(x: clipX, y: block.timelineBaseY)
            let item = clip.isAudioOnly
                ? CanvasItem(audioFileAt: clip.url, origin: origin)
                : CanvasItem(url: clip.url, origin: origin)
            item.trackLayer = clip.lane
            registry[item.id] = item
            items.append(item)
            created.append(item)
            newIDs.insert(item.id)
            noAnimation { worldLayer.addSublayer(item.layer) }
            pendingLoad.append((item, clip, clipX))
        }

        // Load metadata only (without synchronously decoding 70+ posters —
        // visible filmstrip frames will load automatically via updateFilmstrips()).
        for entry in pendingLoad {
            await entry.item.load(skipPoster: true)
            if entry.item.state == .ready {
                let minDur = 1.0 / ProjectSettings.shared.frameRate.fps
                let start = max(0, min(entry.clip.sourceStart, max(0, entry.item.fileDuration - minDur)))
                let dur = max(minDur, min(entry.clip.duration, max(minDur, entry.item.fileDuration - start)))
                entry.item.trim(sourceStart: start, duration: dur, minX: entry.clipX)
            }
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
