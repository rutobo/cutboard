import AppKit

@MainActor
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()

        // App
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "О программе Cutboard", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Настройки…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Скрыть Cutboard", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Завершить Cutboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addSubmenu(appMenu, title: "Cutboard")

        // File
        let file = NSMenu(title: "Файл")
        file.addItem(withTitle: "Новый проект", action: #selector(CanvasView.newProject(_:)), keyEquivalent: "n")
        file.addItem(withTitle: "Сохранить проект…", action: #selector(CanvasView.saveProject(_:)), keyEquivalent: "s")
        file.addItem(.separator())
        file.addItem(withTitle: "Импортировать видео или аудио…", action: #selector(CanvasView.importVideo(_:)), keyEquivalent: "i")
        file.addItem(withTitle: "Импортировать XML-файл…", action: #selector(CanvasView.importXML(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .shift]
        file.addItem(.separator())
        file.addItem(withTitle: "Добавить timeline", action: #selector(CanvasView.addTimeline(_:)), keyEquivalent: "t")
        file.addItem(withTitle: "Экспортировать timeline…", action: #selector(CanvasView.exportTimeline(_:)), keyEquivalent: "e")
        file.addItem(.separator())
        file.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addSubmenu(file, title: "Файл")

        // Edit
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: #selector(CanvasView.undo(_:)), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: #selector(CanvasView.redo(_:)), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Копировать", action: #selector(CanvasView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(CanvasView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Информация о клипе", action: #selector(CanvasView.showClipInfo(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .option]
        edit.addItem(withTitle: "Удалить", action: #selector(CanvasView.delete(_:)), keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!))
            .keyEquivalentModifierMask = []
        edit.addItem(withTitle: "Выбрать все", action: #selector(CanvasView.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Отделить аудио", action: #selector(CanvasView.detachAudio(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Объединить видео и аудио", action: #selector(CanvasView.mergeAudio(_:)), keyEquivalent: "")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Сгруппировать", action: #selector(CanvasView.groupSelection(_:)), keyEquivalent: "g")
        edit.addItem(withTitle: "Разгруппировать", action: #selector(CanvasView.ungroupSelection(_:)), keyEquivalent: "g")
            .keyEquivalentModifierMask = [.command, .shift]
        main.addSubmenu(edit, title: "Правка")

        // View
        let view = NSMenu(title: "Вид")
        view.addItem(withTitle: "Увеличить", action: #selector(CanvasView.zoomIn(_:)), keyEquivalent: "=")
        view.addItem(withTitle: "Уменьшить", action: #selector(CanvasView.zoomOut(_:)), keyEquivalent: "-")
        view.addItem(withTitle: "Масштаб 100%", action: #selector(CanvasView.zoomToActualSize(_:)), keyEquivalent: "0")
        view.addItem(withTitle: "Показать всё", action: #selector(CanvasView.zoomToFit(_:)), keyEquivalent: "1")
        view.addItem(.separator())
        view.addItem(withTitle: "Плавающее превью", action: #selector(CanvasView.togglePreview(_:)), keyEquivalent: "p")
            .keyEquivalentModifierMask = [.command, .shift]
        view.addItem(.separator())
        view.addItem(withTitle: "Полноэкранный режим", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]
        main.addSubmenu(view, title: "Вид")

        // Window
        let window = NSMenu(title: "Окно")
        window.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addSubmenu(window, title: "Окно")
        NSApp.windowsMenu = window

        return main
    }
}

private extension NSMenu {
    func addSubmenu(_ submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        submenu.title = title
        item.submenu = submenu
        addItem(item)
    }
}
