import Foundation

/// Meeting-local evidence. Never trains voices or edits the original transcript.
enum TeamsCaptionCorrelation {
    struct Match: Codable, Sendable {
        let line: Int
        let timestamp: Double
        let originalSpeaker: String
        let speaker: String
        let similarity: Double
        let observedAtSeconds: Double
        let method: String
    }
    struct Result: Codable, Sendable {
        let version: Int
        let eligibleLines: Int
        let observedCaptions: Int
        let captureTruncated: Bool
        let matches: [Match]
        let verifiedKnown: Int
        let conflictingKnown: Int
        let unmatchedLines: [Int]
        let clusterAssignments: [String: String]
        let enrichedTranscript: String
    }
    private struct Observation {
        let name: String
        var words: [String]
        let first: Double
        var last: Double
    }
    private struct Row {
        let index: Int
        let time: Double
        let name: String
        let words: [String]
        let range: NSRange
    }
    private struct Evidence {
        let observation: Int
        let score: Double
    }
    nonisolated private static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
    nonisolated private static func unknown(_ name: String) -> Bool {
        name.range(of: #"^(Remote|[RM]_S\d+|S\d+|Speaker \d+)$"#, options: .regularExpression) != nil
    }
    nonisolated private static func similarity(_ a: [String], _ b: [String]) -> Double {
        guard min(a.count,b.count) >= 3 else { return 0 }
        // Ordered token overlap, tolerant of insertions and deletions.
        var previous = Array(repeating: 0, count: b.count + 1)
        for word in a {
            var current = previous
            for j in b.indices {
                current[j+1] = word == b[j] ? previous[j]+1 : max(previous[j+1],current[j])
            }
            previous = current
        }
        let common = previous[b.count]
        guard common >= 3 else { return 0 }
        return Double(common) / Double(min(a.count,b.count))
    }
    nonisolated private static func observations(_ metadata: TeamsCaptionMetadata, start: Double) -> [Observation] {
        var output: [Observation] = []
        var previous: [String: Int] = [:]
        var baseline = false
        for event in metadata.events {
            guard event.available, let captions = event.captions else {
                baseline = false; previous.removeAll(); continue
            }
            let t = event.observedAtUnix - start
            guard t.isFinite, t >= 0 else { continue }
            var next: [String: Int] = [:]
            let previousIDs = Set(previous.values)
            var used = Set<Int>()
            for caption in captions {
                let name = caption.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
                let words = tokens(caption.text)
                guard !name.isEmpty, name.count <= 150, !name.contains(where: { $0.isNewline || $0 == ":" }), words.count <= 150, !words.isEmpty else { continue }
                let key = name + "\u{1F}" + words.joined(separator: " ")
                if let id = previous[key] { next[key] = id; used.insert(id); continue }
                guard baseline else { next[key] = -1; continue }
                // A growing caption is one observation, not multiple votes.
                let revision = previousIDs.filter { id in
                    guard id >= 0, !used.contains(id) else { return false }
                    let old = output[id]
                    return old.name == name && t-old.last <= 8 && old.words.count < words.count && words.starts(with: old.words)
                }
                if revision.count == 1, let id = revision.first {
                    output[id].words = words; output[id].last = t
                    next[key] = id; used.insert(id)
                } else {
                    next[key] = output.count
                    output.append(Observation(name: name, words: words, first: t, last: t))
                }
            }
            previous = next; baseline = true
        }
        return output.filter { $0.words.count >= 3 }.sorted { $0.first < $1.first }
    }
    nonisolated static func correlate(_ transcript: String, metadata: TeamsCaptionMetadata) -> Result? {
        guard let start = metadata.recordingStartedAtUnix, start.isFinite else { return nil }
        let obs = observations(metadata,start:start)
        guard !obs.isEmpty else { return nil }
        let regex = try! NSRegularExpression(pattern: #"^\[(\d{1,3}:\d{2}(?::\d{2})?)\]\s+([^:]+):\s*(.+)$"#)
        var lines = transcript.components(separatedBy: "\n")
        var rows: [Row] = []
        for i in lines.indices {
            let ns = lines[i] as NSString
            guard let m = regex.firstMatch(in: lines[i], range: NSRange(location:0,length:ns.length)) else { continue }
            let time = ns.substring(with:m.range(at:1)).split(separator:":").compactMap{Double($0)}.reduce(0){$0*60+$1}
            rows.append(Row(index:i,time:time,name:ns.substring(with:m.range(at:2)),words:tokens(ns.substring(with:m.range(at:3))),range:m.range(at:2)))
        }
        // Calibrate receipt delay from strong, unambiguous matches; otherwise use broad window.
        func evidence(_ row: Row, lower: Double, upper: Double) -> Evidence? {
            guard row.words.count >= 3, row.words.count <= 150 else { return nil }
            var best: [String:Evidence] = [:]
            for (id,o) in obs.enumerated() {
                if o.first > row.time + upper { break }
                if o.last < row.time + lower { continue }
                let score = similarity(row.words,o.words)
                if score > (best[o.name]?.score ?? 0) { best[o.name] = Evidence(observation:id,score:score) }
            }
            let ranked = best.values.sorted { $0.score > $1.score }
            guard let top = ranked.first, top.score >= 0.65, ranked.count == 1 || top.score-ranked[1].score >= 0.15 else { return nil }
            return top
        }
        let anchors = rows.compactMap { row -> Double? in
            guard let e = evidence(row,lower:-2,upper:25), e.score >= 0.9, row.words.count >= 5 else { return nil }
            return obs[e.observation].first-row.time
        }.sorted()
        let lag = anchors.count >= 5 ? anchors[anchors.count/2] : nil
        var direct: [Int:Evidence] = [:]
        var votes: [String:[Int:Evidence]] = [:]
        var verified = 0, conflicts = 0
        var unmatched: [Int] = []
        for row in rows {
            guard let e = evidence(row, lower:lag.map{max(-2,$0-8)} ?? -2, upper:lag.map{min(25,$0+15)} ?? 25) else {
                if row.words.count >= 3 { unmatched.append(row.index+1) }; continue
            }
            direct[row.index] = e
            let name = obs[e.observation].name
            if unknown(row.name) {
                // One vote per caption ID; no voting from generic Remote or local microphone clusters.
                if row.name.hasPrefix("R_S"), e.score >= 0.75 { votes[row.name,default:[:]][e.observation] = e }
            } else {
                let a = tokens(row.name), b = tokens(name)
                if a == b || (a.count == 1 && b.first == a.first && Set(obs.filter{tokens($0.name).first == a.first}.map(\.name)).count == 1) { verified += 1 }
                else { conflicts += 1 }
            }
        }
        var clusters: [String:String] = [:]
        for (label, ev) in votes {
            let groups = Dictionary(grouping:ev.keys,by:{obs[$0].name})
            guard let winner = groups.max(by:{$0.value.count < $1.value.count}), winner.value.count >= 5,
                  Double(winner.value.count)/Double(ev.count) >= 0.95 else { continue }
            let times = winner.value.map{obs[$0].first}
            guard (times.max() ?? 0)-(times.min() ?? 0) >= 20 else { continue }
            // Any contrary direct evidence blocks propagation, regardless of score.
            guard !rows.contains(where:{ row in row.name == label && direct[row.index].map{obs[$0.observation].name != winner.key} == true }) else { continue }
            clusters[label] = winner.key
        }
        var matches: [Match] = []
        for row in rows {
            guard unknown(row.name), !row.name.hasPrefix("M_S") else { continue }
            if let e = direct[row.index] {
                let o = obs[e.observation]
                lines[row.index] = (lines[row.index] as NSString).replacingCharacters(in:row.range,with:o.name)
                matches.append(Match(line:row.index+1,timestamp:row.time,originalSpeaker:row.name,speaker:o.name,similarity:e.score,observedAtSeconds:o.first,method:"direct"))
            } else if let name = clusters[row.name] {
                lines[row.index] = (lines[row.index] as NSString).replacingCharacters(in:row.range,with:name)
                matches.append(Match(line:row.index+1,timestamp:row.time,originalSpeaker:row.name,speaker:name,similarity:0,observedAtSeconds:row.time,method:"cluster"))
            }
        }
        // Unmatched is not proof of hallucination. Supply uncertainty, never delete speech.
        let note = "\n\n[Correlation quality: Teams matches are evidence, not proof. Unmatched text is unverified, not necessarily incorrect. Cluster-inferred names are provisional. Known speaker disagreements: \(conflicts). Do not invent additional people from anonymous labels.]"
        return Result(version:2,eligibleLines:rows.filter{$0.words.count >= 3}.count,observedCaptions:obs.count,captureTruncated:metadata.truncated,matches:matches,verifiedKnown:verified,conflictingKnown:conflicts,unmatchedLines:unmatched,clusterAssignments:clusters,enrichedTranscript:lines.joined(separator:"\n")+note)
    }
}

extension TeamsCaptionCorrelation {
    nonisolated static func loadAndCorrelate(_ transcript: String, mixURL: URL?, recordingsDir: URL, stem: String) -> Result? {
        guard UserDefaults.standard.bool(forKey: "TeamsCorrelateCaptions") else { return nil }
        var sidecar: RecordingSidecar?
        if let mixURL {
            let base = mixURL.deletingPathExtension().lastPathComponent
            if base.hasSuffix("_mix"),
               let candidate = RecordingSidecar.readForReimport(
                   fromDirectory: mixURL.deletingLastPathComponent(), basename: String(base.dropLast(4))),
               candidate.files.mix == mixURL.lastPathComponent {
                sidecar = candidate
            }
        }
        if sidecar == nil {
            sidecar = RecordingSidecar.readForReimport(fromDirectory: recordingsDir, basename: stem)
        }
        guard let sidecar, sidecar.appName == "Microsoft Teams", let metadata = sidecar.teamsCaptions else { return nil }
        return correlate(transcript, metadata: metadata)
    }
}
