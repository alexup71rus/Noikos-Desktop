import SwiftUI

struct CompanionMotionBrowser: View {
    let companion: DesktopCompanion
    let modelID: String
    var back: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var model: CompanionModel?
    @State private var stageReady = false
    @State private var sections = [CompanionAnimationSection]()
    @State private var playback: CompanionPlayback?
    @State private var problem: String?
    @State private var hovered: String?
    @State private var bindings = CompanionBindings()
    @State private var editing: String?
    @State private var confirmingReset = false
    @FocusState private var backFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let back {
                    Button(action: back) { Image(systemName: "chevron.left") }
                        .focused($backFocused)
                        .onAppear { backFocused = true }
                        .accessibilityLabel("К моделям")
                        .keyboardShortcut(.cancelAction)
                        .help("К моделям")
                }
                Text("Анимации").font(.title2.weight(.semibold))
                if let model {
                    Text(model.name).font(.title3).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let model, !bindings.changes.isEmpty {
                    Button("Вернуть стандартные") { confirmingReset = true }
                        .buttonStyle(AccentLinkStyle())
                        .accessibilityIdentifier("ResetCompanionEvents")
                        .confirmationDialog("Вернуть стандартные анимации для «" + model.name + "»?",
                                            isPresented: $confirmingReset, titleVisibility: .visible) {
                            Button("Вернуть стандартные", role: .destructive) {
                                save(CompanionBindings(), for: model)
                            }
                            Button("Отмена", role: .cancel) {}
                        }
                }
                if back == nil {
                    Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Закрыть") { dismiss() }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            Divider()
            if let model {
                HStack(spacing: 0) {
                    stage(model)
                        .frame(width: 300)
                        .padding(18)
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(sections, id: \.title) { section in
                                Text(section.title).font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 12).padding(.bottom, 4).padding(.leading, 10)
                                ForEach(section.rows) { item in
                                    row(item, model: model)
                                }
                            }
                            if case .sprite(let sprite) = model, let count = sprite.sequence?.missingTrackCount, count > 0 {
                                Text("В модели есть дополнительные движения без скачанных кадров (\(count)).")
                                    .font(.caption).foregroundStyle(.secondary).padding(10)
                            }
                        }
                        .padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 12)
                    }
                    .overlay {
                        if sections.isEmpty {
                            ContentUnavailableView("Нет доступных анимаций", systemImage: "figure.stand")
                        }
                    }
                }
            } else if let problem {
                ContentUnavailableView("Модель недоступна", systemImage: "exclamationmark.triangle",
                                       description: Text(problem))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 730)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("CompanionMotionBrowser")
        .task(id: modelID) {
            do {
                let model = try companion.previewModel(modelID)
                self.model = model
                bindings = companion.bindings(for: modelID)
                sections = model.animationSections
            } catch { problem = error.localizedDescription }
        }
        .task(id: playback?.start) {
            guard let current = playback else { return }
            // Avoid overflowing the sleep interval on a malformed, very long clip.
            while current.elapsed < current.duration {
                let delay = min(60, current.duration - current.elapsed)
                do { try await Task.sleep(for: .seconds(max(0, delay))) } catch { return }
            }
            if playback?.start == current.start { playback = nil }
        }
    }

    private func stage(_ model: CompanionModel) -> some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [Color.accentForeground.opacity(0.06), Color.accentForeground.opacity(0.14)],
                                         startPoint: .top, endPoint: .bottom))
                GeometryReader { area in
                    // A Metal surface attached during AppKit's sheet transition can stay
                    // transparent. The gallery already has a visible window.
                    if case .live = model, back == nil, !stageReady {
                        MotionStageAnchor { stageReady = true }
                    } else {
                        portrait(model)
                            .frame(width: area.size.width, height: area.size.height)
                    }
                }
                .padding(10)
                .accessibilityHidden(true)
            }
            .frame(maxHeight: .infinity)
            Group {
                if let problem {
                    Text(problem).foregroundStyle(Color.errorText).lineLimit(3).help(problem)
                } else if let playback {
                    HStack(spacing: 10) {
                        Button { self.playback = nil } label: {
                            Image(systemName: "stop.circle.fill").font(.title2).foregroundStyle(Color.accentForeground)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Остановить показ")
                        .accessibilityIdentifier("StopCompanionAnimation")
                        VStack(alignment: .leading, spacing: 5) {
                            Text(playback.item.name).lineLimit(1)
                            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                                ProgressView(value: min(1, playback.elapsed / playback.duration))
                                    .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack(spacing: 4) {
                        Label("Посмотреть анимацию", systemImage: "play.circle")
                        Label("Выбрать события", systemImage: "slider.horizontal.3")
                    }.foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .frame(height: 46)
        }
    }

    @ViewBuilder private func portrait(_ model: CompanionModel) -> some View {
        let phase = playback?.phase ?? .idle
        let idle = playback != nil && phase == .idle
        let rate = companion.frameRate
        let level = { [playback] in playback?.level ?? 0 }
        Group {
            switch model {
            case .cloud:
                NoikosCat(phase: phase, level: level, frameRate: rate, animateIdle: idle, previewing: playback != nil)
                    .id(playback?.start)
            case .live(let character):
                LiveCharacterView(character: character, phase: phase, level: level, frameRate: rate,
                                  followsPointer: false, animateIdle: idle && playback?.isReaction == true,
                                  physicsStrength: companion.physicsStrength(for: modelID), preview: playback)
            case .sprite(let sprite):
                CompanionSpriteView(sprite: sprite, phase: phase, level: level, dragging: false,
                                    frameInterval: rate.interval, animateIdle: idle, previewTrack: playback?.track,
                                    previewing: playback != nil)
                    .id(playback?.start)
            }
        }
    }

    private func row(_ item: CompanionAnimation, model: CompanionModel) -> some View {
        let active = playback?.item.id == item.id
        let trigger = item.problem ?? item.trigger(idleEnabled: companion.animateIdle, events: bindings[item])
        let custom = bindings.changes[item.bindingID] != nil
        return HStack(spacing: 0) {
            playbackButton(item, model: model, active: active, trigger: trigger)
            if item.problem == nil {
                Button {
                    editing = item.id
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(custom ? Color.accentForeground : Color.secondary)
                        .frame(width: 30, height: 30)
                        .background(custom ? Color.selectedSurface : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityIdentifier("CompanionEvents-" + item.id)
                .accessibilityLabel("Когда выполнять «" + item.name + "»")
                .help("Когда выполнять")
                .popover(isPresented: Binding(get: { editing == item.id }, set: { if !$0 { editing = nil } })) {
                    eventPicker(item, model: model)
                }
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(active ? Color.selectedSurface : hovered == item.id ? Color.primary.opacity(0.055) : .clear)
        }
        .onHover { inside in
            if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
        }
    }

    private func eventPicker(_ item: CompanionAnimation, model: CompanionModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Когда выполнять").font(.headline)
            Text(item.name).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            Divider()
            ForEach(CompanionEvent.allCases, id: \.self) { event in
                Toggle(event.title, isOn: Binding(get: {
                    bindings[item].contains(event)
                }, set: { checked in
                    var next = bindings
                    if checked { next[item].insert(event) }
                    else { next[item].remove(event) }
                    save(next, for: model)
                }))
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("CompanionEvent-" + event.rawValue)
            }
            Text("Если вариантов несколько, они выбираются случайно без повторов подряд.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button("Только вручную") {
                    var next = bindings
                    next[item] = []
                    save(next, for: model)
                }.disabled(bindings[item].isEmpty)
                Spacer()
                Button("Сбросить") {
                    var next = bindings
                    next[item] = item.defaultEvents
                    save(next, for: model)
                }.disabled(bindings[item] == item.defaultEvents)
            }
        }
        .padding(16)
        .frame(width: 272)
    }

    private func save(_ next: CompanionBindings, for model: CompanionModel) {
        do {
            try companion.setBindings(next, for: modelID, model: model)
            bindings = next
            problem = nil
        } catch {
            editing = nil
            problem = error.localizedDescription
        }
    }

    private func playbackButton(_ item: CompanionAnimation, model: CompanionModel,
                                active: Bool, trigger: String) -> some View {
        return Button {
            problem = nil
            if active {
                playback = nil
            } else {
                do { playback = try item.play(on: model) }
                catch { playback = nil; problem = error.localizedDescription }
            }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: item.problem != nil ? "exclamationmark.circle" : active ? "stop.circle.fill" : "play.circle")
                    .font(.system(size: 19))
                    .foregroundStyle(Color.accentForeground)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(trigger).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if let duration = item.duration ?? (active ? playback?.duration : nil) {
                    Text(duration.formatted(.number.precision(.fractionLength(0...1))) + " с")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.problem != nil)
        .accessibilityLabel((active ? "Остановить " : "Показать ") + item.name)
        .accessibilityHint(trigger)
        .accessibilityIdentifier("CompanionMotion-" + item.id)
        .help(item.name + " · " + trigger)
    }
}

private struct MotionStageAnchor: NSViewControllerRepresentable {
    let ready: () -> Void

    final class Controller: NSViewController {
        var ready: (() -> Void)?

        override func loadView() { view = NSView() }

        override func viewDidAppear() {
            super.viewDidAppear()
            guard let ready else { return }
            self.ready = nil
            DispatchQueue.main.async { ready() }
        }
    }

    func makeNSViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.ready = ready
        return controller
    }

    func updateNSViewController(_ controller: Controller, context: Context) {}
}
