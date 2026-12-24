import SwiftUI
import DoviRemuxerCore

struct HybridGenerateOptionsView: View {
    @Bindable var hybrid: HybridModel
    let context: RemuxModel
    let inspectL5: (Bool) -> Void
    @State private var cutsValidation: (identity: String, error: String?)?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let issues = hybrid.generationIssues(context: context)
            let proresStatus = hybrid.workingStatuses[.prores]
            let movie = hybrid.selectedProRes
            let movieDetails = movie.map { localized("\($0.frames) frames · FPS \($0.fps.formatted(.number.precision(.fractionLength(3))))") }
            HStack(spacing: 8) {
                Text(localized("ProRes")).font(.headline).fixedSize()
                    .foregroundStyle(proresStatus?.color ?? .primary).fastHelp(proresStatus?.help ?? "")
                    .frame(width: 75, alignment: .leading)
                HStack(spacing: 4) {
                    if let base = hybrid.base, base.pathExtension.lowercased() == "mov" {
                        PopUpPicker(title: localized("ProRes in use"), selection: .constant(base), labels: \.lastPathComponent, values: [base]).disabled(true)
                        InfoTip(text: [localized("Existing MOV — no re-encoding"), base.path, movieDetails].compactMap { $0 }.joined(separator: "\n\n"))
                            .frame(width: 24, height: 24)
                    } else {
                        PopUpPicker(title: localized("ProRes in use"), selection: Binding(get: {
                            hybrid.generationOptions.newProResID != nil ? nil : movie?.stamp ?? hybrid.generationOptions.prores
                        }, set: { hybrid.selectProRes($0) }),
                            labels: { $0.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? localized("Render new") },
                            values: [nil] + proresChoices.map(Optional.some))
                        FileLoadButton(title: localized("ProRes file"), file: Binding(get: {
                            movie?.url ?? hybrid.generationOptions.prores.map { URL(fileURLWithPath: $0.path) }
                        }, set: { _ in hybrid.selectProRes(nil) }),
                            error: movie == nil && hybrid.generationOptions.prores != nil ? hybrid.error : nil,
                            validating: movie == nil && hybrid.generationOptions.prores != nil,
                            details: movieDetails,
                            removeTitle: localized("Render new"), choose: { hybrid.chooseProRes() })
                    }
                }
            }.frame(height: 24)
            if hybrid.base?.pathExtension.lowercased() != "mov" {
                Group {
                    setting(localized("Encoder")) {
                        PopUpPicker(title: localized("Encoder"), selection: $hybrid.generationOptions.encoder,
                                    labels: { encoder in
                                        guard let movie else { return encoder.title }
                                        return movie.needsReview ? localized("Unverified") : movie.encoder?.title ?? localized("Unknown")
                                    }, values: movie == nil ? ProResEncoder.allCases : [hybrid.generationOptions.encoder])
                    }
                    setting(localized("Profile")) {
                        PopUpPicker(title: localized("Profile"), selection: $hybrid.generationOptions.profile,
                                    labels: { profile in
                                        if let movie { return movie.needsReview ? localized("Unverified") : movie.profile.map { ProResEncoder.profiles[$0] } ?? localized("Unknown") }
                                        return profile.map { ProResEncoder.profiles[$0] } ?? localized("Default: \(ProResEncoder.profiles[hybrid.generationOptions.encoder.defaultProfile])")
                                    }, values: movie == nil ? [nil] + ProResEncoder.profiles.indices.map(Optional.some) : [hybrid.generationOptions.profile])
                    }
                }.disabled(hybrid.selectedProRes != nil)
                if hybrid.generationPrepared?.fel ?? (hybrid.asset?.tracks.first(where: { $0.kind == .video })?.dvProfile == 7) {
                    setting(localized("FEL input")) {
                        HStack(spacing: 4) {
                            PopUpPicker(title: localized("FEL input"), selection: $hybrid.generationOptions.reconstructFEL,
                                        labels: { value in
                                            if let movie { return movie.reconstructedFEL.map { $0 ? localized("FEL reconstruction") : localized("BL only") } ?? localized("Unverified") }
                                            return value ? localized("FEL reconstruction") : localized("BL only")
                                        }, values: movie == nil ? [true, false] : [hybrid.generationOptions.reconstructFEL])
                                .disabled(hybrid.selectedProRes != nil)
                            if let warning = issues.fel ?? (!hybrid.generationOptions.reconstructFEL ? localized("The enhancement layer is excluded from analysis.") : nil) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .frame(width: 24, height: 24)
                                    .fastHelp(warning).accessibilityLabel(warning)
                            }
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 6) {
                Text(localized("Dovi analysis")).font(.headline)
                if let issue = issues.analysis {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .fastHelp(issue).accessibilityLabel(issue)
                }
                Spacer(minLength: 8)
                Toggle(localized("Check frame count"), isOn: $hybrid.generationOptions.validateRPUFrames).fixedSize()
                    .help(localized("Checks that the source RPU and ProRes have the same frame count. Turn off to trim the working RPU or repeat its last frame to match ProRes. The source RPU stays unchanged."))
                if let warning = hybrid.generationPrepared?.frameCountWarning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .fastHelp(warning).accessibilityLabel(warning)
                }
            }.frame(minHeight: 24)
            setting(localized("MDL"), tip: localized("Auto uses RPU metadata or the source mastering display to choose the analysis mastering level.")
                    + (hybrid.generationPrepared.map { "\n\n" + $0.masteringSource } ?? "")) {
                HStack(spacing: 4) {
                    PopUpPicker(title: localized("MDL"), selection: $hybrid.generationOptions.mastering,
                                labels: { $0?.name ?? localized("Auto") }, values: [nil] + MasteringDisplay.allCases.map(Optional.some))
                    if let prepared = hybrid.generationPrepared, prepared.mastering == nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .frame(width: 24, height: 24)
                            .fastHelp(prepared.masteringSource).accessibilityLabel(prepared.masteringSource)
                    }
                }
            }
            setting(localized("L1 tuning")) {
                let tunings = [localized("Legacy CM4"), localized("Most highlight detail"), localized("More highlight detail"), localized("Balanced"), localized("Less highlight detail"), localized("Least highlight detail")]
                PopUpPicker(title: localized("L1 tuning"), selection: $hybrid.generationOptions.tuning,
                            labels: { "\($0) · \(tunings[$0])" }, values: Array(tunings.indices))
            }
            setting(localized("Cuts")) {
                HStack(spacing: 4) {
                    PopUpPicker(title: localized("Cuts"), selection: Binding(get: { hybrid.generationOptions.cuts }, set: { hybrid.selectCuts($0) }), labels: \.title,
                        values: hybrid.base?.pathExtension.lowercased() == "mov" ? [.file(hybrid.generationOptions.cuts.url)]
                            : hybrid.donor != nil || hybrid.generationOptions.cuts == .donor ? [.base, .donor, .file(hybrid.generationOptions.cuts.url)]
                            : [.base, .file(hybrid.generationOptions.cuts.url)],
                        disabled: (hybrid.baseRPUAvailable ? [] : [.base])
                            + (hybrid.donorRPUAvailable ? [] : [.donor]))
                    if usesCutsFile {
                        FileLoadButton(title: localized("Cuts file"), file: Binding(get: { hybrid.generationOptions.cuts.url }, set: { hybrid.selectCuts(.file($0)) }), required: true,
                                       error: cutsValidation?.identity == cutsIdentity ? cutsValidation?.error : nil,
                                       validating: hybrid.generationOptions.cuts.url != nil && cutsValidation?.identity != cutsIdentity,
                                       choose: { hybrid.chooseCuts() })
                    }
                }
            }
            RPUFixView(options: $hybrid.generationOptions.analysisL5, prepared: nil, baseRPUAvailable: false, donorRPUAvailable: false,
                       chooseJSON: { _ in hybrid.chooseAnalysisJSON() }, saveJSON: { hybrid.saveJSON($0, name: $1) }, inspectL5: { inspectL5(true) },
                       analysisEnabled: $hybrid.generationOptions.separateAnalysisL5, detectL5: { hybrid.detectL5(analysis: true, context: context) }, l5Error: hybrid.l5Error(analysis: true), resolvedL5: hybrid.generationPrepared?.analysisL5, resolvedL5Source: hybrid.generationPrepared?.analysisL5Source,
                       resolvedL5Warning: hybrid.generationPrepared?.analysisL5Warning, sourceCount: hybrid.base == nil ? 0 : 1)
            Divider()
        }
        .task(id: cutsIdentity) {
            cutsValidation = nil
            guard let file = hybrid.generationOptions.cuts.url else { return }
            let identity = cutsIdentity, fps = cutsFPS
            let error = await Task.detached(priority: .utility) {
                do { _ = try SceneCuts.read(file, fps: fps); return nil as String? }
                catch { return error.localizedDescription }
            }.value
            guard !Task.isCancelled else { return }
            cutsValidation = (identity, error)
        }
    }
    private var proresChoices: [FileStamp] {
        let files = hybrid.proresMovies.map(\.stamp)
        if let selected = hybrid.generationOptions.prores, !files.contains(selected) { return [selected] + files }
        return files
    }
    private var usesCutsFile: Bool {
        if case .file = hybrid.generationOptions.cuts { return true }
        return false
    }
    private var cutsFPS: String {
        hybrid.generationOptions.fps.isEmpty ? hybrid.asset?.tracks.first(where: { $0.kind == .video })?.frameRate ?? "" : hybrid.generationOptions.fps
    }
    private var cutsIdentity: String {
        guard let file = hybrid.generationOptions.cuts.url else { return "" }
        return ((try? FileStamp(file).key) ?? file.path) + "|" + cutsFPS
    }
    private func setting<Content: View>(_ title: String, tip: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(title).fixedSize()
                if let tip { InfoTip(text: tip).fixedSize() }
            }.frame(width: 75, alignment: .leading)
            content().frame(maxWidth: .infinity).frame(height: 24)
        }
    }
}
