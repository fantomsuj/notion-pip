import Foundation

/// One queued event, stamped when it happened.
struct AnalyticsQueuedEvent: Equatable, Sendable {
    let sequence: UInt64
    let event: AnalyticsEvent
    let timestamp: Date
}

/// Builds the body for PostHog's `/batch/` endpoint.
enum PostHogBatchEncoder {
    static let libraryName = "perch-macos"

    static func body(
        for events: [AnalyticsQueuedEvent],
        apiKey: String,
        distinctID: String,
        context: AnalyticsContext
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let batch = events.map { queued in
            var properties = queued.event.properties
            properties["distinct_id"] = .string(distinctID)
            properties["$lib"] = .string(libraryName)
            properties["$lib_version"] = .string(context.appVersion)
            properties["app_version"] = .string(context.appVersion)
            properties["app_build"] = .string(context.appBuild)
            properties["os_version"] = .string(context.osVersion)
            properties["developer_build"] = .bool(context.isDeveloperBuild)
            // Anonymous events: no person profile, and no city or country
            // looked up from the request's IP address.
            properties["$process_person_profile"] = .bool(false)
            properties["$geoip_disable"] = .bool(true)
            return Payload.Event(
                event: queued.event.name,
                properties: properties,
                timestamp: formatter.string(from: queued.timestamp)
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Payload(apiKey: apiKey, batch: batch))
    }

    private struct Payload: Encodable {
        struct Event: Encodable {
            let event: String
            let properties: [String: AnalyticsValue]
            let timestamp: String
        }

        let apiKey: String
        let batch: [Event]

        enum CodingKeys: String, CodingKey {
            case apiKey = "api_key"
            case batch
        }
    }
}
