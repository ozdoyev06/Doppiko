import SwiftUI

struct AddonsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var manager = AddonManager.shared
    @State private var confirmRemove = false
    var body: some View {
        VStack(alignment:.leading,spacing:28) {
            VStack(alignment:.leading,spacing:8) {
                Text(model.ui("Add-ons", "Дополнения")).font(DoppikoTheme.font(25,weight:.medium)).tracking(-0.65)
                Text(model.ui("Optional tools.", "По необходимости."))
                    .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted)
            }
            VStack(alignment:.leading,spacing:23) {
                HStack(spacing:15) {
                    Image(systemName:"person.crop.rectangle").font(.system(size:29,weight:.regular))
                        .frame(width:62,height:62).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:17))
                    VStack(alignment:.leading,spacing:5) {
                        Text("Komek.AI").font(DoppikoTheme.font(21,weight:.medium)).tracking(-0.4)
                        Text(manager.installedURL == nil ? model.ui("Head control", "Управление головой") : manager.isRunning ? model.ui("Running", "Открыт") : model.ui("Installed", "Установлен") + " · " + manager.version)
                            .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    }
                    Spacer()
                    if manager.isBusy { ProgressView().controlSize(.small) }
                }
                Text(model.ui("Move the cursor with your head. See your face and landmarks locally.", "Курсор головой. Камера и точки лица обрабатываются на Mac."))
                    .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted).lineSpacing(4)
                    .fixedSize(horizontal:false,vertical:true)
                HStack(spacing:18) {
                    Label(model.ui("Camera", "Камера"),systemImage:"camera")
                    Label { Text(model.ui("On-device", "На Mac")) } icon: { DoppikoSymbol(.privacy, size: 12) }
                }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                controls
                if !manager.status.isEmpty { Text(statusMessage).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted).textSelection(.enabled) }
                if let error = manager.error {
                    VStack(alignment: .leading, spacing: 7) {
                        Label { Text(errorMessage(error)) } icon: { DoppikoSymbol(.warning, size: 12) }
                        DisclosureGroup(model.ui("Details", "Подробности")) {
                            Text(error).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted).textSelection(.enabled)
                        }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                    }.font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.ink)
                }
            }
            .padding(25).background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:24))
            VStack(alignment:.leading,spacing:9) {
                Text(model.ui("Separate install", "Отдельная установка")).font(DoppikoTheme.font(13,weight:.medium))
                Text(model.ui("Komek requests its own camera and cursor access. Control starts in its own window.", "Komek запрашивает свои разрешения. Камера и управление включаются в его окне кнопкой «Начать»."))
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted).lineSpacing(4)
                Text(model.ui("Say “Open Komek AI”.", "Скажите: «Открой Комек АИ»."))
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                if manager.installedURL == nil {
                    Text(model.ui("Private GitHub download. Install the ZIP here.", "Для загрузки нужен доступ к GitHub. Скачанный ZIP установите здесь."))
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.tertiary).lineSpacing(3)
                }
            }
        }
        .onAppear { manager.refresh() }
        .confirmationDialog(model.ui("Remove Komek.AI?", "Удалить Komek.AI?"),isPresented:$confirmRemove) {
            Button(model.ui("Move to Trash", "В Корзину"),role:.destructive) { manager.uninstall() }
            Button(model.ui("Cancel", "Отмена"),role:.cancel) { }
        }
    }
    @ViewBuilder private var controls: some View {
        if manager.installedURL == nil {
            HStack(spacing:12) {
                Button { manager.download() } label: {
                    Label { Text(model.ui("Download", "Скачать")) } icon: { DoppikoSymbol(.download, size: 13) }
                }.buttonStyle(DoppikoButtonStyle(primary:true))
                Button(model.ui("Install package…", "Установить пакет…")) { manager.choosePackage() }.buttonStyle(DoppikoButtonStyle())
            }.disabled(manager.isBusy)
            if manager.isRunning {
                Button(model.ui("Stop running copy", "Остановить текущую копию")) { manager.stop() }
                    .buttonStyle(.plain).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            }
        } else {
            HStack(spacing:12) {
                Button { manager.launch() } label: {
                    Label { Text(model.ui("Open", "Открыть")) } icon: { DoppikoSymbol(.externalLink, size: 13) }
                }.buttonStyle(DoppikoButtonStyle(primary:true))
                if manager.isRunning { Button(model.ui("Stop", "Остановить")) { manager.stop() }.buttonStyle(DoppikoButtonStyle()) }
                Menu {
                    Button(model.ui("Update package…", "Обновить пакет…")) { manager.choosePackage() }.disabled(manager.isRunning)
                    Button(model.ui("Show in Finder", "Показать в Finder")) { manager.reveal() }
                    Button(model.ui("Remove…", "Удалить…"),role:.destructive) { confirmRemove = true }.disabled(manager.isRunning)
                } label: { Image(systemName:"ellipsis").frame(width:28,height:28) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(model.ui("Add-on actions", "Действия с дополнением"))
            }.disabled(manager.isBusy)
        }
    }

    private var statusMessage: String {
        guard model.profile.language == .english else { return manager.status }
        if manager.status.range(of: "[А-Яа-яЁё]", options: .regularExpression) == nil { return manager.status }
        return [
            "Устанавливаю Komek.AI…": "Installing…",
            "Установлено. Камера и управление включаются в окне Komek.AI.": "Installed. Start control in Komek.",
            "Открываю Komek.AI…": "Opening…",
            "Окно Komek.AI открыто. Нажмите «Начать», когда будете готовы.": "Open. Press Start in Komek when ready.",
            "Останавливаю Komek.AI и камеру…": "Stopping camera and control…",
            "Удаляю дополнение…": "Removing…",
            "Komek.AI перемещён в Корзину.": "Moved to Trash."
        ][manager.status] ?? model.ui("Ready.", "Готово.")
    }

    private func errorMessage(_ error: String) -> String {
        guard model.profile.language == .english else { return error }
        return [
            "Сначала остановите Komek.AI перед обновлением.": "Stop Komek before updating.",
            "Сначала остановите Komek.AI.": "Stop Komek first.",
            "Остановите управление в окне Komek.AI и повторите.": "Stop control in Komek, then try again.",
            "Выберите собранный Komek.AI Head Control.app или ZIP с ним. Архив исходников не является установочным пакетом.": "Choose the built app or its ZIP, rather than the source-code archive."
        ][error] ?? "Couldn't complete this action."
    }
}
