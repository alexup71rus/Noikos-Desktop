import AppKit
import Combine

// Each open menu owns its observation, including the companion's context menu.
@MainActor
private final class ScreenCommentsMenuItem: NSMenuItem {
    var statusUpdates: AnyCancellable?
}

extension ApplicationController {
    // Menu bar, status item and the local key monitor share the same targets.
    private enum Command: String {
        case settings = ",", newChat = "n", close = "w", quit = "q"

        var item: (title: String, selector: Selector) {
            switch self {
            case .settings: ("Настройки…", #selector(ApplicationController.showSettings))
            case .newChat: ("Новый чат", #selector(ApplicationController.startChat))
            case .close: ("Закрыть окно", #selector(ApplicationController.closeActiveWindow))
            case .quit: ("Завершить SuperGem", #selector(ApplicationController.quit))
            }
        }
    }

    private func action(_ command: Command) -> NSMenuItem {
        let item = command.item
        return action(item.title, item.selector, command.rawValue)
    }

    func handleMenuShortcut(_ key: String?) -> Bool {
        guard let key, let command = Command(rawValue: key) else { return false }
        return NSApp.sendAction(command.item.selector, to: self, from: nil)
    }

    func statusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(action("Открыть SuperGem", #selector(showMain), ""))
        menu.addItem(action(.newChat))
        menu.addItem(.separator())
        let character = action("Показывать персонажа", #selector(setCompanionVisibility(_:)), "")
        character.state = companion.enabled ? .on : .off
        menu.addItem(character)
        addConversationControls(to: menu)
        menu.addItem(.separator())
        menu.addItem(action(.settings))
        menu.addItem(action(.quit))
        return menu
    }

    @objc private func setCompanionVisibility(_ sender: NSMenuItem) {
        let desired = sender.state != .on
        if companion.enabled != desired { companion.enabled = desired }
    }

    @objc private func setCompanionClickThrough(_ sender: NSMenuItem) {
        guard companion.enabled else { return }
        companion.clickThrough = sender.state != .on
    }

    func addLiveControl(to menu: NSMenu) {
        guard dialogue.enabled else { return }
        if dialogue.active {
            menu.addItem(action("Завершить разговор", #selector(endLiveFromMenu), ""))
        } else if workspace.blocked || (!dialogue.usesGPTLive && workspace.models.checkingModel) {
            let item = menu.addItem(withTitle: "Начать Live", action: nil, keyEquivalent: "")
            item.subtitle = "Дождитесь завершения текущей операции"
        } else {
            menu.addItem(action("Начать Live", #selector(startLiveFromMenu), ""))
        }
    }

    func addConversationControls(to menu: NSMenu) {
        if companion.enabled {
            let clicks = action("Пропускать клики", #selector(setCompanionClickThrough(_:)), "")
            clicks.state = companion.clickThrough ? .on : .off
            clicks.toolTip = "Чтобы снова перемещать персонажа, снимите галочку в меню SuperGem."
            menu.addItem(clicks)
        }
        addLiveControl(to: menu)
        if dialogue.enabled && dialogue.usesGPTLive {
            // Always show the destination before opting in to sending a full display to OpenAI.
            let live = dialogue.liveScreen
            let item = action("Просмотр экрана в GPT Live…", #selector(openVoiceSettings), "")
            item.subtitle = !live.enabled ? "Выключен" : (live.hasAccess ? "По просьбе · OpenAI" : "Нет доступа к экрану")
            menu.addItem(item)
            return
        }
        let comments = dialogue.screenComments
        comments.refreshAccess()
        let item = ScreenCommentsMenuItem(title: "Комментарии к экрану", action: #selector(setScreenComments(_:)), keyEquivalent: "")
        item.target = self
        item.state = comments.enabled ? .on : .off
        item.subtitle = screenCommentSubtitle()
        item.statusUpdates = comments.objectWillChange
            .merge(with: dialogue.$stage.dropFirst().map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] in
                guard let self, let item else { return }
                let subtitle = self.screenCommentSubtitle()
                if item.subtitle != subtitle { item.subtitle = subtitle }
            }
        menu.addItem(item)
        if comments.isPaused {
            menu.addItem(action("Возобновить комментарии", #selector(resumeScreenComments), ""))
        }
    }

    private func screenCommentSubtitle() -> String {
        let comments = dialogue.screenComments
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion,
                                                      models: workspace.models, chat: workspace.chat)
        if availability.issue == nil, comments.state == .waiting,
           let last = comments.lastCheck, let next = comments.nextCheck {
            return last + "  →  " + next.formatted(date: .omitted, time: .standard)
        }
        return availability.summary
    }

    // Apply the action the user saw. The state may change while AppKit tracks a menu.
    @objc private func setScreenComments(_ sender: NSMenuItem) {
        dialogue.screenComments.enabled = sender.state != .on
    }

    @objc private func resumeScreenComments() {
        if dialogue.screenComments.isPaused { dialogue.screenComments.setPause(0) }
    }

    @objc private func startLiveFromMenu() {
        if !dialogue.active && dialogue.enabled { toggleDialogue() }
    }

    @objc private func endLiveFromMenu() {
        if dialogue.active { dialogue.end() }
    }

    @objc private func showSettings() { openSettings(preferences) }
    @objc private func openVoiceSettings() { openSettings(.voice) }

    private func action(_ title: String, _ selector: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    func makeMenu() -> NSMenu {
        let bar = NSMenu()
        let app = NSMenu()
        app.addItem(action(.settings))
        app.addItem(.separator())
        app.addItem(action(.quit))
        let file = NSMenu(title: "Файл")
        file.addItem(action(.newChat))
        file.addItem(action(.close))
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [app, file, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            bar.addItem(item)
        }
        return bar
    }
}
