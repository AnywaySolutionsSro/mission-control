import SwiftUI
import UniformTypeIdentifiers

/// The project's logo and the ways to set it: "Find a logo" (the host looks through the
/// repository and shows what it found, to pick from), "Choose file…" and "Remove". Nothing
/// here needs the supervisor or its key.
struct ProjectLogoCard: View {
    let model: AppModel
    let page: ProjectPageStore

    static let fileTypes: [UTType] = [.png, .jpeg, .svg, .icns]

    var body: some View {
        @Bindable var logos = model.logos
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.md) {
                ProjectBadge(logos: model.logos, projectPath: page.projectPath, name: page.name, size: 40)
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    SectionLabel(title: "Logo")
                    Text(verbatim: Self.caption(hasLogo: model.logos.hasLogo(page.projectPath)))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: Metrics.sm) {
                Button(action: find) {
                    PillLabel(title: "Find a logo", symbol: "sparkle.magnifyingglass", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .help("Look through this project for images that could be its logo")
                Button(action: chooseFile) {
                    PillLabel(title: "Choose file…", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .help("Use a PNG, JPEG, SVG or ICNS file (1 MB at most)")
                if model.logos.hasLogo(page.projectPath) {
                    Button(action: remove) {
                        PillLabel(title: "Remove", symbol: nil, key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .help("Go back to the generated monogram")
                }
            }
            .disabled(!model.canChangeLogo)
            if let search = model.logos.search, search.projectPath == page.projectPath {
                LogoSearchResults(model: model, search: search)
            }
        }
        .padding(Metrics.lg)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .fileImporter(isPresented: $logos.isPickingFile, allowedContentTypes: Self.fileTypes, onCompletion: model.logoFilePicked)
    }

    static func caption(hasLogo: Bool) -> String {
        hasLogo
            ? "Shown wherever this project appears."
            : "No logo yet: the monogram stands in wherever this project appears."
    }

    func find() {
        model.findProjectLogos()
    }

    func chooseFile() {
        model.beginLogoFilePick()
    }

    func remove() {
        model.clearProjectLogo()
    }
}

/// What "Find a logo" found: a grid to pick from, or that there was nothing.
struct LogoSearchResults: View {
    let model: AppModel
    let search: LogoSearch

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let choices = search.choices {
                if choices.isEmpty {
                    Text("No image in this project looks like a logo. Choose a file instead.")
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Pick one to set it as the logo.")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                    LogoChoiceGrid(model: model, choices: choices, source: .search)
                }
            } else {
                HStack(spacing: Metrics.sm) {
                    ProgressView().controlSize(.small)
                    Text("Looking through the project…")
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            Button(action: close) {
                Text(search.choices == nil ? "Cancel" : "Close")
            }
            .buttonStyle(PillStyle(kind: .quiet))
        }
    }

    func close() {
        model.closeLogoSearch()
    }
}

/// Candidate logos as tiles; a click on one is the user's choice.
struct LogoChoiceGrid: View {
    let model: AppModel
    let choices: [LogoChoiceModel]
    let source: LogoPickSource

    static let columns = [GridItem(.adaptive(minimum: LogoChoiceTile.size, maximum: LogoChoiceTile.size), spacing: Metrics.sm)]

    var body: some View {
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: Metrics.sm) {
            ForEach(choices) { choice in
                LogoChoiceTile(model: model, choice: choice, source: source)
            }
        }
    }
}

struct LogoChoiceTile: View {
    static let size: CGFloat = 64

    let model: AppModel
    let choice: LogoChoiceModel
    let source: LogoPickSource

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
        Button(action: pick) {
            Image(decorative: choice.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .padding(Metrics.sm)
                .frame(width: Self.size, height: Self.size)
                .background(Palette.well, in: shape)
                .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("Set as the logo: " + choice.label)
        .accessibilityLabel(Text(verbatim: "Set as the logo: " + choice.label))
    }

    func pick() {
        model.pickLogo(choice, from: source)
    }
}
