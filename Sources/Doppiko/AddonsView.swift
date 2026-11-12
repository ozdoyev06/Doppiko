import SwiftUI

struct AddonsView: View {
    @ObservedObject private var manager = AddonManager.shared
    @State private var confirmRemove = false
    var body: some View {
        VStack(alignment:.leading,spacing:28) {
            VStack(alignment:.leading,spacing:8) {
                Text("Дополнения").font(DoppikoTheme.font(25,weight:.medium)).tracking(-0.65)
                Text("Отдельные возможности, когда они нужны.")
                    .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted)
            }
            VStack(alignment:.leading,spacing:23) {
                HStack(spacing:15) {
                    Image(systemName:"face.dashed").font(.system(size:31,weight:.light))
                        .frame(width:62,height:62).background(Color.white.opacity(0.055),in:RoundedRectangle(cornerRadius:17))
                    VStack(alignment:.leading,spacing:5) {
                        Text("Komek.AI").font(DoppikoTheme.font(21,weight:.medium)).tracking(-0.4)
                        Text(manager.installedURL == nil ? "Управление движениями головы" : manager.isRunning ? "Открыт" : "Установлен · " + manager.version)
                            .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    }
                    Spacer()
                    if manager.isBusy { ProgressView().controlSize(.small) }
                }
                Text("Плавно двигайте курсор головой. Камера показывает лицо и его ключевые точки; калибровка подстраивает управление под вас.")
                    .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted).lineSpacing(4)
                    .fixedSize(horizontal:false,vertical:true)
                HStack(spacing:18) {
                    Label("Камера Mac",systemImage:"camera")
                    Label("На устройстве",systemImage:"checkmark.shield")
                }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                controls
                if !manager.status.isEmpty { Text(manager.status).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted).textSelection(.enabled) }
                if let error = manager.error { Label(error,systemImage:"exclamationmark.circle").font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.ink).textSelection(.enabled) }
            }
            .padding(25).background(Color.white.opacity(0.035),in:RoundedRectangle(cornerRadius:24))
            VStack(alignment:.leading,spacing:9) {
                Text("Скачивается отдельно").font(DoppikoTheme.font(13,weight:.medium))
                Text("Doppiko работает без Komek.AI. Дополнение само запрашивает камеру и доступ к курсору. Открытие приложения не включает управление — вы запускаете его кнопкой «Начать».")
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted).lineSpacing(4)
                Text("Можно сказать: «Открой Комек АИ».").font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                if manager.installedURL == nil {
                    Text("Скачайте ZIP, затем выберите «Установить пакет». Для загрузки нужен доступ к репозиторию Doppiko.")
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.tertiary).lineSpacing(3)
                }
            }
        }
        .onAppear { manager.refresh() }
        .confirmationDialog("Удалить Komek.AI?",isPresented:$confirmRemove) {
            Button("Переместить в Корзину",role:.destructive) { manager.uninstall() }
            Button("Отмена",role:.cancel) { }
        }
    }
    @ViewBuilder private var controls: some View {
        if manager.installedURL == nil {
            HStack(spacing:12) {
                Button { manager.download() } label: { Label("Скачать",systemImage:"arrow.down") }.buttonStyle(DoppikoButtonStyle(primary:true))
                Button("Установить пакет…") { manager.choosePackage() }.buttonStyle(DoppikoButtonStyle())
            }.disabled(manager.isBusy)
            if manager.isRunning {
                Button("Остановить открытую копию Komek.AI") { manager.stop() }
                    .buttonStyle(.plain).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            }
        } else {
            HStack(spacing:12) {
                Button { manager.launch() } label: { Label("Открыть",systemImage:"arrow.up.forward.app") }.buttonStyle(DoppikoButtonStyle(primary:true))
                if manager.isRunning { Button("Остановить") { manager.stop() }.buttonStyle(DoppikoButtonStyle()) }
                Menu {
                    Button("Обновить из пакета…") { manager.choosePackage() }.disabled(manager.isRunning)
                    Button("Показать в Finder") { manager.reveal() }
                    Button("Удалить…",role:.destructive) { confirmRemove = true }.disabled(manager.isRunning)
                } label: { Image(systemName:"ellipsis").frame(width:28,height:28) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Действия с дополнением")
            }.disabled(manager.isBusy)
        }
    }
}
