import Foundation

public struct RemoteProjectChoice: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public init(id: UUID, name: String) { self.id = id; self.name = name }
}

/// Display and selection only. Job credentials, bookmarks and folder paths stay on the Mac.
public struct RemoteProjectState: Codable, Hashable, Sendable {
    public let enabled: Bool
    public let prepared: Bool
    public let jobs: [RemoteProjectChoice]
    public let presets: [RemoteProjectChoice]
    public let activeJob: UUID?
    public let preset: UUID?
    public let clientName: String
    public let jobName: String
    public let eventDate: Date?
    public let camera: String
    public let contributor: String
    public let route: String?
    public let uploadStatus: [String]
    public let setupMessage: String?
    public init(enabled: Bool, prepared: Bool, jobs: [RemoteProjectChoice], presets: [RemoteProjectChoice],
                activeJob: UUID?, preset: UUID?, clientName: String, jobName: String, eventDate: Date?,
                camera: String, contributor: String, route: String?, uploadStatus: [String], setupMessage: String?) {
        self.enabled = enabled
        self.prepared = prepared
        self.jobs = jobs
        self.presets = presets
        self.activeJob = activeJob
        self.preset = preset
        self.clientName = clientName
        self.jobName = jobName
        self.eventDate = eventDate
        self.camera = camera
        self.contributor = contributor
        self.route = route
        self.uploadStatus = uploadStatus
        self.setupMessage = setupMessage
    }
}

public enum RemoteProjectAction: Codable, Hashable, Sendable {
    case enable(Bool)
    case prepare(job: UUID?, client: String, title: String, date: Date, contributor: String, camera: String, preset: UUID)
}
