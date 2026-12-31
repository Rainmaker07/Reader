import SwiftData
import SwiftUI

/// The bars over the page: closing, chapters, translation and the menu on top, the slider below.
extension ReaderView {
    // MARK: Overlay

    var topBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)

                Button { showingChapters = true } label: {
                    VStack(spacing: 1) {
                        Text(givenTitle ?? session.manga.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        HStack(spacing: 4) {
                            if privately { Image(systemName: "eyeglasses").accessibilityLabel("Private Reading") }
                            Text(chapter.displayTitle).lineLimit(1)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .contentShape(.capsule)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows all chapters")

                Menu {
                    if translation != nil {
                        Button("Show Original", systemImage: "xmark") { stopTranslating() }
                    }
                    Picker("Translate From", selection: Binding(get: { translation == nil ? nil : language },
                                                                set: { if let choice = $0 { translate(from: choice) } })) {
                        ForEach(PageLanguage.allCases) { Text($0.label).tag(PageLanguage?.some($0)) }
                    }
                } label: {
                    Image(systemName: "translate").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                        .foregroundStyle(translation != nil ? Color.accentColor : Color.primary)
                        .symbolEffect(.pulse, isActive: translation != nil && translator.working > 0)
                } primaryAction: {
                    if translation != nil { stopTranslating() } else if let language { translate(from: language) } else { choosingLanguage = true }
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .accessibilityLabel("Translate to English")
                .accessibilityAddTraits(translation != nil ? .isSelected : [])

                FavoriteLookup(key: chapterKey) { menu(favorite: $0) }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
    }

    func menu(favorite: FavoriteChapter?) -> some View {
        Menu {
            favoriteButtons(favorite)
            if !session.queue.isEmpty {
                Toggle("Continue with Next Favorite", systemImage: "heart.text.square", isOn: $followFavorites)
            }
            Divider()
            Button(autoScrolling ? "Stop Auto-Scroll" : "Auto-Scroll", systemImage: autoScrolling ? "stop.fill" : "play.fill") {
                autoScrolling.toggle()
                if autoScrolling { overlay = false }
            }
            .disabled(pages.isEmpty)
            Toggle("Private Reading", systemImage: "eyeglasses", isOn: $privately)
            Button("Reader Options…", systemImage: "slider.horizontal.3") { showingOptions = true }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 22, height: 22)
        }
    }

    @ViewBuilder
    func favoriteButtons(_ favorite: FavoriteChapter?) -> some View {
        if let favorite {
            Button("Favorite Tags…", systemImage: "tag") { taggingFavorite = favorite }
            Button("Favorite Cover…", systemImage: "crop") { choosingCover = favorite }
            Button("Remove from Favorites", systemImage: "heart.slash") { favorite.remove(asking: $unfavoriting, context: context) }
        } else {
            Button("Add Chapter to Favorites", systemImage: "heart") {
                let favorite = FavoriteChapter(manga: session.manga, chapter: chapter)
                context.insert(favorite)
                taggingFavorite = favorite
            }
        }
    }

    var bottomBar: some View {
        VStack(spacing: 10) {
            if autoScrolling {
                AutoScrollBar { overlay = false } stop: { autoScrolling = false }
            }
            controls
        }
    }

    var controls: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                // Right to left, forward is to the left, as on the slider.
                chapterButton(forward: activeMode == .rightToLeft, leading: true)

                HStack(spacing: 12) {
                    if pages.count > 1 {
                        Slider(
                            value: Binding(
                                get: { scrub ?? Double(min(current ?? 0, pages.count - 1)) },
                                set: { if scrubbing { scrub = $0 } else { current = Int($0.rounded()) } }),
                            in: 0...Double(pages.count - 1), step: 1
                        ) { editing in
                            // Jumping only once the finger lifts keeps every page in between from being loaded.
                            scrubbing = editing
                            if !editing, let target = scrub {
                                current = Int(target.rounded())
                                scrub = nil
                            }
                        }
                        .environment(\.layoutDirection, activeMode == .rightToLeft ? .rightToLeft : .leftToRight)
                    } else {
                        Spacer()
                    }
                    Text("\(min((scrub.map { Int($0.rounded()) } ?? current ?? 0) + 1, max(pages.count, 1))) / \(pages.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)

                chapterButton(forward: activeMode != .rightToLeft, leading: false)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    func chapterButton(forward: Bool, leading: Bool) -> some View {
        Button {
            if forward { goOn() } else if let step = previousStep { open(step) }
        } label: {
            Image(systemName: leading ? "backward.end.fill" : "forward.end.fill").frame(width: 22, height: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .disabled(forward ? nextStep == nil : previousStep == nil)
        .accessibilityLabel(forward ? "Next Chapter" : "Previous Chapter")
    }
}
