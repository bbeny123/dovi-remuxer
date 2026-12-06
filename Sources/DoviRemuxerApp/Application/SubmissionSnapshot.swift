import Foundation
import DoviRemuxerCore

/// Bind preflight to the selected source inclusions and shared settings at Run.
@MainActor struct SubmissionSnapshot {
    private let sources: [(url: URL, inclusion: SourceInclusion)]
    private let extensions: Set<String>
    private let output: String
    private let working: String
    private let createSubfolder: Bool
    private let tools: Tools?
    private let rpuLocation: ArtifactLocation
    private let findRPUInOutput: Bool
    private let findRPUAtSource: Bool

    init(sources: [(url: URL, inclusion: SourceInclusion)], extensions: Set<String>, directories: WorkspaceDirectories, context: RemuxModel) {
        self.sources = sources; self.extensions = extensions
        output = directories.outputPath; working = directories.workingPath; createSubfolder = directories.createSubfolder
        tools = context.tools
        rpuLocation = context.configuration.rpuLocation
        findRPUInOutput = context.configuration.findRPUInOutput
        findRPUAtSource = context.configuration.findRPUAtSource
    }

    func validate(_ current: SubmissionSnapshot, session: SourceSession, settingsUnchanged: Bool = true) throws {
        let selected = session.inputs.filter {
            extensions.contains($0.pathExtension.lowercased()) && session.sourceInclusion($0).selected
        }
        guard settingsUnchanged, output == current.output, working == current.working, createSubfolder == current.createSubfolder, tools == current.tools,
              rpuLocation == current.rpuLocation, findRPUInOutput == current.findRPUInOutput, findRPUAtSource == current.findRPUAtSource,
              sources.map(\.url) == selected, sources.count == current.sources.count,
              zip(sources, current.sources).allSatisfy({ original, current in original.url == current.url && original.inclusion === current.inclusion }),
              sources.allSatisfy({ session.sourceInclusion($0.url) === $0.inclusion }) else {
            throw DoviRemuxerError(localized("Inputs or settings changed. Run again."))
        }
    }
}
