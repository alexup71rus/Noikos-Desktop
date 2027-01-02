import AppKit

extension ApplicationController {
    // Menu bar, status item and the local key monitor share the same targets.
    private enum Command: String {
        case settings = ",", newChat = "n", close = "w", quit = "q"

        var item: (title: String, selector: Selector) {
            switch self {
            case .settings: ("Настройки…", #selector(ApplicationController.showSettings))
            case .newChat: ("Новый чат", #selector(ApplicationController.startChat))
            case .close: ("Закрыть окно", #selector(ApplicationController.closeActiveWindow))
            case .quit: ("Завершить Noikos", #selector(ApplicationController.quit))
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
        menu.addItem(action("Открыть Noikos", #selector(showMain), ""))
        menu.addItem(action(.newChat))
        let local = workspace.skills.visibleCards
        let saved = workspace.skills.savedCards.cards
        if !local.isEmpty || !saved.isEmpty {
            let cards = NSMenu(title: "Карточки")
            for card in saved {
                let item = action(card.title, #selector(openSavedCardItem(_:)), "")
                item.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
                item.representedObject = card.id
                cards.addItem(item)
            }
            if !saved.isEmpty && !local.isEmpty { cards.addItem(.separator()) }
            for skill in local {
                let item = action(skill.title, #selector(openLocalCard(_:)), "")
                item.image = NSImage(systemSymbolName: skill.icon, accessibilityDescription: nil)
                item.representedObject = skill.id
                cards.addItem(item)
            }
            menu.addItem(withTitle: cards.title, action: nil, keyEquivalent: "").submenu = cards
        }
        menu.addItem(.separator())
        let character = action("Показывать персонажа", #selector(setCompanionVisibility(_:)), "")
        character.state = companion.enabled ? .on : .off
        menu.addItem(character)
        addConversationControls(to: menu)
        menu.addItem(.separator())
        menu.addItem(action(.settings))
        menu.addItem(mobileRepositoryItem())
        menu.addItem(action(.quit))
        return menu
    }

    @objc private func openSavedCardItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        openSavedCard(id)
    }

    @objc private func openLocalCard(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, workspace.skills.canOpenCard(id) else { return }
        openCard(id)
    }

    // NSHostingView disables custom actions during AppKit menu validation.
    // Route the character's commands through the same controller as the status item.
    func companionMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(action("Открыть чат", #selector(showMain), ""))
        addConversationControls(to: menu)
        menu.addItem(.separator())
        menu.addItem(action("Настроить персонажа…", #selector(openCompanionSettings), ""))
        menu.addItem(action("Скрыть", #selector(hideCompanion), ""))
        return menu
    }

    @objc private func openCompanionSettings() { openSettings(.companion) }
    @objc private func hideCompanion() { companion.enabled = false }

    @objc private func setCompanionVisibility(_ sender: NSMenuItem) {
        let desired = sender.state != .on
        if companion.enabled != desired { companion.enabled = desired }
    }

    @objc private func setCompanionClickThrough(_ sender: NSMenuItem) {
        guard companion.enabled else { return }
        companion.clickThrough = sender.state != .on
    }

    private struct CompanionAction {
        let modelID: String
        let bindingID: String?
    }

    private func companionActions(_ sections: [CompanionAnimationSection]) -> NSMenu {
        let menu = NSMenu(title: "Действия")
        let active = companion.repeatingAction?.item.bindingID
        func command(_ title: String, id: String?) -> NSMenuItem {
            let item = action(title, #selector(chooseCompanionAction(_:)), "")
            item.state = active == id ? .on : .off
            item.representedObject = CompanionAction(modelID: companion.selection, bindingID: id)
            return item
        }
        menu.addItem(command(active == nil ? "Без повтора" : "Остановить повтор", id: nil))
        menu.addItem(.separator())
        for section in sections {
            if sections.count > 1 { menu.addItem(.sectionHeader(title: section.title)) }
            var occurrences: [String: Int] = [:]
            for clip in section.rows {
                let item = command(clip.name, id: clip.bindingID)
                occurrences[clip.name, default: 0] += 1
                if let number = occurrences[clip.name], number > 1 { item.subtitle = "Вариант \(number)" }
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func chooseCompanionAction(_ sender: NSMenuItem) {
        guard companion.enabled, let choice = sender.representedObject as? CompanionAction,
              choice.modelID == companion.selection else { return }
        do {
            try companion.setRepeatingAction(sender.state == .on ? nil : choice.bindingID)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Не удалось запустить действие"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func addLiveControl(to menu: NSMenu) {
        guard dialogue.enabled else { return }
        if dialogue.active {
            menu.addItem(action("Завершить разговор", #selector(endLiveFromMenu), ""))
        } else if workspace.blocked || (!dialogue.usesGPTLive && workspace.chat.checkingConversationModel) {
            let item = menu.addItem(withTitle: "Начать Live", action: nil, keyEquivalent: "")
            item.subtitle = "Дождитесь завершения текущей операции"
        } else {
            menu.addItem(action("Начать Live", #selector(startLiveFromMenu), ""))
        }
    }

    private func addConversationControls(to menu: NSMenu) {
        if companion.enabled {
            let sections = companion.actionSections
            if !sections.isEmpty {
                let actions = menu.addItem(withTitle: "Действия", action: nil, keyEquivalent: "")
                actions.submenu = companionActions(sections)
            }
            let clicks = action("Пропускать клики", #selector(setCompanionClickThrough(_:)), "")
            clicks.state = companion.clickThrough ? .on : .off
            menu.addItem(clicks)
        }
        addLiveControl(to: menu)
        if dialogue.enabled && dialogue.usesGPTLive {
            // Always show the destination before opting in to sending a full display to OpenAI.
            let live = dialogue.liveScreen
            let item = action("Просмотр экрана в GPT Live…", #selector(openScreenSettings), "")
            item.subtitle = !live.enabled ? "Выключен" : (live.hasAccess ? "По просьбе · OpenAI" : "Нет доступа к экрану")
            menu.addItem(item)
            return
        }
        let viewing = dialogue.screenViewing
        viewing.refreshAccess()
        let availability = ScreenViewingAvailability(viewing: viewing, dialogue: dialogue, models: workspace.models,
                                                     chat: workspace.chat)
        let canStart = viewing.enabled && availability.issue == nil
        let target = viewing.target(for: workspace.chat)
        if viewing.alongside != nil || canStart {
            let nearby = action("Побыть рядом", #selector(setAlongside(_:)), "")
            nearby.state = viewing.alongside == nil ? .off : .on
            nearby.toolTip = "Автоскриншот на каждую голосовую реплику"
            nearby.representedObject = target
            menu.addItem(nearby)
        }
        if viewing.comments != nil || canStart {
            let comments = action("Комментарии к экрану", #selector(setScreenComments(_:)), "")
            comments.state = viewing.comments == nil ? .off : .on
            comments.representedObject = target
            comments.toolTip = "Иногда комментировать увиденное вслух"
            comments.subtitle = viewing.comments?.pause?.title ?? viewing.comments?.warning ?? viewing.comments?.lastCheck
            menu.addItem(comments)
            if let session = viewing.comments, session.pause == .browsingHistory, !workspace.navigationBlocked {
                let resume = action("Вернуться в исходный чат", #selector(returnToCommentChat(_:)), "")
                resume.representedObject = session
                menu.addItem(resume)
            }
            if let session = viewing.comments, session.failure != nil {
                let retry = action("Повторить проверку", #selector(retryComments(_:)), "")
                retry.representedObject = session
                menu.addItem(retry)
            }
        }
        menu.addItem(action("Настройки экрана…", #selector(openScreenSettings), ""))
    }

    // Apply the action the user saw. The state may change while AppKit tracks a menu.
    @objc private func setAlongside(_ sender: NSMenuItem) {
        if sender.state == .on { dialogue.screenViewing.endAlongside() }
        else if let target = sender.representedObject as? ScreenViewing.Target {
            dialogue.screenViewing.startAlongside(for: target)
        }
    }

    @objc private func returnToCommentChat(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? ScreenCommentary else { return }
        Task {
            guard dialogue.screenViewing.comments === session, session.pause == .browsingHistory else { return }
            await workspace.select(session.chatID)
            if workspace.tab.id == session.chatID { showMain() }
        }
    }

    @objc private func retryComments(_ sender: NSMenuItem) {
        (sender.representedObject as? ScreenCommentary)?.retry()
    }

    @objc private func setScreenComments(_ sender: NSMenuItem) {
        if sender.state == .on { dialogue.screenViewing.endComments() }
        else if let target = sender.representedObject as? ScreenViewing.Target {
            dialogue.screenViewing.startComments(for: target)
        }
    }

    @objc private func startLiveFromMenu() {
        if !dialogue.active && dialogue.enabled { toggleDialogue() }
    }

    @objc private func endLiveFromMenu() {
        if dialogue.active { dialogue.end() }
    }

    @objc private func showSettings() { openSettings(preferences) }
    @objc private func openScreenSettings() { openSettings(.screen) }

    @objc private func openMobileRepository() { NSWorkspace.shared.open(GeneralPreferences.mobileRepository) }

    private func mobileRepositoryItem() -> NSMenuItem {
        action("Мобильная версия на GitHub", #selector(openMobileRepository), "")
    }

    private func action(_ title: String, _ selector: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    func makeMenu() -> NSMenu {
        let bar = NSMenu()
        let app = NSMenu()
        app.addItem(action(.settings))
        app.addItem(mobileRepositoryItem())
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
