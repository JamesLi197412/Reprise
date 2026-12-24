import CLibMPV
import Foundation
import PlaybackCore

/// Translates `libmpv`'s `track-list` (`MPV_FORMAT_NODE`) into owned `MediaTrack` values.
enum MPVTrackParser {
    private static let bitmapCodecs: Set<String> = [
        "hdmv_pgs_subtitle",
        "pgssub",
        "dvd_subtitle",
        "dvdsub",
        "dvb_subtitle",
        "dvbsub",
        "xsub",
        "hdmv_text_subtitle"
    ]

    static func parseTrackList(from node: UnsafePointer<mpv_node>?) -> [MediaTrack] {
        guard let node, reprise_mpv_node_format(node) == MPV_FORMAT_NODE_ARRAY else {
            return []
        }

        let count = Int(reprise_mpv_node_list_count(node))
        var tracks: [MediaTrack] = []
        tracks.reserveCapacity(count)

        for i in 0..<count {
            guard let item = reprise_mpv_node_list_value_at(node, Int32(i)),
                  reprise_mpv_node_format(item) == MPV_FORMAT_NODE_MAP else {
                continue
            }
            if let track = parseTrackMap(item) {
                tracks.append(track)
            }
        }
        return tracks
    }

    private static func parseTrackMap(_ mapNode: UnsafePointer<mpv_node>) -> MediaTrack? {
        let count = Int(reprise_mpv_node_list_count(mapNode))

        var id: Int?
        var ffIndex: Int?
        var kind: TrackKind?
        var language: String?
        var title: String?
        var codec: String?
        var channelCount: Int?
        var isDefault = false
        var isForced = false
        var isHearingImpaired = false
        var isVisualImpaired = false
        var isImage = false
        var isExternal = false
        var isSelected = false
        var externalFilename: String?

        for i in 0..<count {
            guard let keyPtr = reprise_mpv_node_list_key_at(mapNode, Int32(i)),
                  let valNode = reprise_mpv_node_list_value_at(mapNode, Int32(i)) else {
                continue
            }
            let key = String(cString: keyPtr)
            switch key {
            case "id":
                id = Int(reprise_mpv_node_int64(valNode))
            case "ff-index":
                ffIndex = Int(reprise_mpv_node_int64(valNode))
            case "type":
                if let typePtr = reprise_mpv_node_string(valNode) {
                    switch String(cString: typePtr) {
                    case "video": kind = .video
                    case "audio": kind = .audio
                    case "sub": kind = .subtitle
                    default: break
                    }
                }
            case "lang":
                if let ptr = reprise_mpv_node_string(valNode) {
                    let s = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { language = s }
                }
            case "title":
                if let ptr = reprise_mpv_node_string(valNode) {
                    let s = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { title = s }
                }
            case "codec":
                if let ptr = reprise_mpv_node_string(valNode) {
                    let s = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { codec = s }
                }
            case "demux-channel-count":
                let ch = Int(reprise_mpv_node_int64(valNode))
                if ch > 0 { channelCount = ch }
            case "default":
                isDefault = reprise_mpv_node_flag(valNode)
            case "forced":
                isForced = reprise_mpv_node_flag(valNode)
            case "hearing-impaired":
                isHearingImpaired = reprise_mpv_node_flag(valNode)
            case "visual-impaired":
                isVisualImpaired = reprise_mpv_node_flag(valNode)
            case "image":
                isImage = reprise_mpv_node_flag(valNode)
            case "external":
                isExternal = reprise_mpv_node_flag(valNode)
            case "selected":
                isSelected = reprise_mpv_node_flag(valNode)
            case "external-filename":
                if let ptr = reprise_mpv_node_string(valNode) {
                    let s = String(cString: ptr)
                    if !s.isEmpty {
                        externalFilename = URL(fileURLWithPath: s).lastPathComponent
                    }
                }
            default:
                break
            }
        }

        guard let trackID = id, let trackKind = kind else {
            return nil
        }

        let loweredCodec = codec?.lowercased() ?? ""
        let isBitmapSub = (trackKind == .subtitle) && (isImage || bitmapCodecs.contains(loweredCodec))
        let loweredTitle = title?.lowercased() ?? ""
        let isCommentary = loweredTitle.contains("commentary") || loweredTitle.contains("kommentar")

        return MediaTrack(
            id: trackID,
            ffIndex: ffIndex,
            kind: trackKind,
            language: language,
            title: title,
            codec: codec,
            channelCount: channelCount,
            isDefault: isDefault,
            isForced: isForced,
            isHearingImpaired: isHearingImpaired,
            isVisualImpaired: isVisualImpaired,
            isCommentary: isCommentary,
            isBitmap: isBitmapSub,
            isExternal: isExternal,
            isSelected: isSelected,
            externalFilename: externalFilename
        )
    }
}
