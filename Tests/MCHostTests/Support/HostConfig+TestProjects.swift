import MCProtocol
@testable import MCHost

extension HostConfig {
    /// This config with `paths` added as explicit projects (P1), after its sources.
    func addingProjects(_ paths: [String]) -> HostConfig {
        var copy = self
        copy.setProjectSources(projectSources + paths.map { ProjectSource(path: $0, kind: .project) })
        return copy
    }
}
