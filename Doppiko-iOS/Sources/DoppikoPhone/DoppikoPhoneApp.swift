import SwiftUI

@main struct DoppikoPhoneApp: App {
    var body: some Scene { WindowGroup { Studio() } }
}

struct Studio: View {
    @Environment(\.accessibilityReduceMotion) var reduced
    @Environment(\.colorScheme) var scheme
    @FocusState var focused: Bool
    @FocusState var searching: Bool
    @GestureState var delta: CGFloat = 0
    @State var drawer = false
    @State var query = ""
    @State var chats = Conversation.samples
    @State var selected: UUID?
    @State var draft = ""
    @State var ephemeral = false
    @State var page: Page?
    @State var sheetPath = NavigationPath()
    @State var focusAfterSheetDismissal = false
    @State var mode = "Авто"
    @State var theme = "Системная"
    @State var accent = "Синий"
    @State var voice = false
    @State var muted = false
    @State var dictating = false
    @State var voiceName = "Marin"
    @State var voiceSpeed = 1.0
    @State var thinking = false
    @State var alternative = Set<UUID>()
    @State var response: Task<Void,Never>?
    @State var toast = ""
    @State var toastTask: Task<Void,Never>?
    @State var photo: Int?
    @State var tool = ""
    @State var rename: UUID?
    @State var pendingDelete: UUID?
    @State var newTitle = ""
    @State var selectedProject: String?
    @State var projects = ["Фотография","Путешествия"]
    @State var newProject = ""
    @State var tasks = [DemoTask(title:"План на неделю"),DemoTask(title:"Урок французского",enabled:false)]
    @State var taskTitle = ""
    @State var taskTime = Date()
    @State var integrations = Set<String>()
    @State var nickname = "Профиль"
    @State var custom = ""
    @State var memory = false
    @State var haptics = true
    @State var codeDraft = ""
    @State var codeTasks = ["Собрать экран чата","Настроить тёмную тему"]
    @State var galleryIndex: Int?
    @State var saved = Set<UUID>()
    @State var start = Date()
    var active: Conversation? { chats.first { $0.id==selected } }
    var text: String { draft.trimmingCharacters(in:.whitespacesAndNewlines) }
    var accentColor: Color {
        switch accent {case "Зелёный":return .green; case "Фиолетовый":return .purple
        case "Розовый":return .pink; case "Оранжевый":return .orange; default:return Color(red:0.025,green:0.49,blue:1)}
    }
    var surface:Color {scheme == .dark ? Color(white:0.105) : Color(white:0.975)}
    var spring: Animation? { reduced ? nil : .interpolatingSpring(stiffness:460,damping:38) }
    var ease: Animation? { reduced ? nil : .timingCurve(0.25,0.1,0.25,1,duration:0.24) }
    var versionCaption: String {
        let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.1.0"
        let build=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
        return "Doppiko \(version) (\(build)) · Демо интерфейса. Изменения сбрасываются при перезапуске."
    }
    init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        _selected = State(initialValue: arguments.contains("-example") ? Conversation.samples.first?.id : nil)
        _drawer = State(initialValue: arguments.contains("-menu"))
        _page = State(initialValue: arguments.contains("-tools") ? .tools : arguments.contains("-settings") ? .settings : nil)
        _voice = State(initialValue: arguments.contains("-voice"))
        _theme = State(initialValue: arguments.contains("-dark") ? "Тёмная" : "Системная")
        #endif
    }
    var body: some View {
        stage
            .tint(.primary)
            .preferredColorScheme(theme=="Системная" ? nil : theme=="Тёмная" ? .dark : .light)
            .sheet(item:$page,onDismiss:{
                sheetPath=NavigationPath()
                if focusAfterSheetDismissal {
                    focusAfterSheetDismissal=false
                    focused=true
                }
            }) { p in
                NavigationStack(path:$sheetPath) {
                    panelPage(p)
                        .navigationDestination(for:Page.self) { panelPage($0) }
                        .toolbar {
                            ToolbarItem(placement:.topBarTrailing) {
                                Button {page=nil} label:{Image(systemName:"xmark").font(.body.weight(.medium)).frame(width:44,height:44)}.accessibilityLabel("Закрыть")
                            }
                        }
                }
                .tint(.primary)
                .presentationDetents(shortSheet(p) ? [.medium,.large] : [.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
            }
            .alert("Название чата",isPresented:Binding(get:{rename != nil},set:{if !$0 {rename=nil}})) {
                TextField("Название",text:$newTitle)
                Button("Сохранить") {
                    let value=newTitle.trimmingCharacters(in:.whitespacesAndNewlines)
                    if let i=chats.firstIndex(where:{$0.id==rename}), !value.isEmpty {chats[i].name=value}
                }.disabled(newTitle.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                Button("Отмена",role:.cancel) {}
            }
            .confirmationDialog("Удалить чат из демоверсии?",isPresented:Binding(get:{pendingDelete != nil},set:{if !$0 {pendingDelete=nil}}),titleVisibility:.visible) {
                Button("Удалить",role:.destructive) {
                    guard let id=pendingDelete else {return}
                    if id==selected {fresh()}
                    chats.removeAll{$0.id==id}
                }
            }
    }
    func shortSheet(_ p:Page)->Bool { [.more,.model,.share,.audio,.tools].contains(p) }
    var stage: some View {
        GeometryReader { geo in
            let width=min(380,geo.size.width*0.88)
            let progress=min(1,max(0,(drawer ? 1.0 : 0.0)+delta/width))
            ZStack(alignment:.leading) {
                VStack(spacing:0) {
                    header
                    conversation
                    composer
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .background(Color(uiColor:.systemBackground).ignoresSafeArea())
                .accessibilityHidden(drawer)
                .overlay(alignment:.top) {
                    if !toast.isEmpty {
                        Text(toast).font(.subheadline.weight(.medium)).padding(.horizontal,16).padding(.vertical,10)
                            .background(.thickMaterial,in:Capsule()).padding(.top,56).transition(.opacity.combined(with:.move(edge:.top)))
                    }
                }
                if progress>0 {
                    Color.black.opacity(0.29*progress).ignoresSafeArea().onTapGesture {slide(false)}
                }
                Group {
                    sidebar.frame(width:width).frame(maxHeight:.infinity)
                        .background(surface.ignoresSafeArea()).offset(x:width*(progress-1))
                        .accessibilityHidden(!drawer).allowsHitTesting(drawer)
                }
            }
            .animation(delta==0 ? spring : nil,value:delta==0)
            .simultaneousGesture(DragGesture(minimumDistance:10).updating($delta) { g,v,t in
                guard (drawer || g.startLocation.x<24),abs(g.translation.width)>abs(g.translation.height) else{return}
                t.animation=nil;v=g.translation.width
            }.onEnded { g in
                guard (drawer || g.startLocation.x<24),abs(g.translation.width)>abs(g.translation.height) else{return}
                let fraction=(drawer ? 1.0:0.0)+g.translation.width/width
                slide(g.velocity.width >= 620 || (g.velocity.width > -620 && fraction>=0.5))
            })
        }.buttonStyle(Touch())
    }
    func slide(_ show:Bool) {
        focused=false;searching=false
        if !show {query=""}
        if haptics && drawer != show { UISelectionFeedbackGenerator().selectionChanged() }
        withAnimation(spring){drawer=show}
    }
    func showPage(_ p:Page) {
        if drawer { slide(false) }
        else if haptics { UIImpactFeedbackGenerator(style:.soft).impactOccurred() }
        focused=false;searching=false;sheetPath=NavigationPath();page=p
    }
    func notify(_ value:String){
        toastTask?.cancel()
        withAnimation(ease){toast=value}
        toastTask=Task {
            try? await Task.sleep(for:.seconds(1.8))
            if !Task.isCancelled {withAnimation(ease){toast=""}}
        }
    }
    func stop() { response?.cancel();thinking=false }
    func open(_ id:UUID?,temp:Bool=false,project:String?=nil) {
        stop()
        if ephemeral, let old=selected {chats.removeAll{$0.id==old}}
        slide(false);page=nil;draft="";photo=nil;tool="";dictating=false;voice=false;muted=false
        selected=id;ephemeral=temp;selectedProject=project ?? active?.project
    }
    func fresh(){open(nil)}
    var header: some View {
        HStack {
            Button {slide(true)} label:{Glyph("sidebar-menu","line.3.horizontal",24).frame(width:44,height:44)}
                .accessibilityLabel("Меню").panel(Circle())
            if mode != "Авто" && !ephemeral && selectedProject == nil && !voice { Button(mode){showPage(.model)}.font(.subheadline.weight(.medium)) }
            if ephemeral {Glyph("chat-bubble-dashed","bubble.left",19);Text("Временный").font(.subheadline)}
            else if let name=selectedProject {Text(name).font(.headline).lineLimit(1)}
            Spacer()
            if voice {
                Button {showPage(.audio)} label:{Glyph("sliders","slider.horizontal.3").frame(width:44,height:44)}
                    .accessibilityLabel("Настройки голоса").panel(Circle())
            } else {
                HStack(spacing:0) {
                    Button {fresh()} label:{Glyph("square-and-pencil","square.and.pencil",23).frame(width:44,height:44)}
                        .accessibilityLabel("Новый чат")
                    Menu {
                        Button {showPage(.model)} label:{Label("Модель · "+mode,systemImage:"sparkles")}
                        Button {open(nil,temp:!ephemeral)} label:{Label(ephemeral ? "Закрыть временный чат":"Временный чат",systemImage:"bubble.left")}
                        if let chat=active,!ephemeral {
                            Button {showPage(.share)} label:{Label("Поделиться",systemImage:"square.and.arrow.up")}
                            editMenu(chat)
                        }
                        Button {showPage(.settings)} label:{Label("Настройки",systemImage:"gearshape")}
                    } label:{Glyph("ellipsis-horizontal","ellipsis",22).frame(width:44,height:44)}.accessibilityLabel("Ещё")
                }.panel(Capsule())
            }
        }.padding(.horizontal,16).padding(.vertical,6).animation(ease,value:voice)
    }
    var visible:[Conversation] {
        chats.filter { c in !c.archived && !(ephemeral && c.id==selected) &&
            (query.isEmpty || c.name.localizedCaseInsensitiveContains(query) || c.lines.contains{$0.text.localizedCaseInsensitiveContains(query)}) }
        .sorted { $0.pinned && !$1.pinned }
    }
    var sidebar:some View {
        VStack(spacing:0) {
            HStack {
                Text("Doppiko").font(.system(size:25,weight:.semibold)).tracking(-0.7)
                Spacer()
                Button {fresh()} label:{Glyph("square-and-pencil","square.and.pencil",23).frame(width:44,height:44)}
                    .accessibilityLabel("Новый чат")
            }.frame(height:56).padding(.leading,21).padding(.trailing,10)
            HStack(spacing:10){
                Glyph("magnifying-glass-lg","magnifyingglass",19).foregroundStyle(.secondary)
                TextField("Поиск чатов",text:$query).focused($searching).submitLabel(.search)
                    .accessibilityLabel("Поиск чатов")
                if !query.isEmpty {
                    Button {query=""} label:{Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).frame(width:44,height:44)}
                        .accessibilityLabel("Очистить поиск")
                }
            }.padding(.horizontal,13).frame(minHeight:44).background(.primary.opacity(0.055),in:Capsule())
             .padding(.horizontal,14).padding(.top,5).padding(.bottom,13)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if query.isEmpty {
                        Button {fresh()} label:{
                            HStack(spacing:14){Glyph("square-and-pencil","square.and.pencil",24);Text("Новый чат");Spacer()}
                                .frame(minHeight:46).padding(.horizontal,21)
                        }
                        ForEach(Page.navigation.indices,id:\.self){ index in
                            let p=Page.navigation[index]
                            Button {showPage(p)} label:{
                                HStack(spacing:14){
                                    SidebarGlyph(page:p,active:drawer && page==nil,delay:35*index)
                                    Text(p.rawValue);Spacer()
                                }.frame(minHeight:46).padding(.horizontal,21)
                            }
                        }
                        Divider().padding(.horizontal,20).padding(.vertical,13)
                    }
                    Text(query.isEmpty ? "Чаты":"Результаты").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal,21).padding(.bottom,8)
                    if visible.isEmpty {Text("Чаты не найдены").foregroundStyle(.secondary).padding(.horizontal,21)}
                    ForEach(visible){ chat in
                        Button {open(chat.id)} label:{
                            HStack {
                                Text(chat.name).lineLimit(1);Spacer()
                                if chat.pinned {Glyph("pin-fill","pin.fill",15).foregroundStyle(.secondary)}
                            }.padding(.horizontal,11).frame(minHeight:44)
                            .background(.primary.opacity(chat.id==selected ? 0.065:0),in:RoundedRectangle(cornerRadius:13))
                        }.contextMenu {editMenu(chat)}.padding(.horizontal,10)
                    }
                }.padding(.bottom,18)
            }.scrollDismissesKeyboard(.interactively).scrollIndicators(.hidden)
            Divider().padding(.horizontal,18)
            Button {showPage(.settings)} label:{
                HStack(spacing:12){
                    Glyph("person","person",18).frame(width:32,height:32).background(.primary.opacity(0.075),in:Circle())
                    Text(nickname.isEmpty ? "Профиль":nickname).fontWeight(.medium).lineLimit(1)
                    Spacer();Glyph("gear","gearshape",22)
                }.padding(.horizontal,20).frame(minHeight:62)
            }
        }.font(.body).accessibilityAction(.escape){slide(false)}
    }
    @ViewBuilder func editMenu(_ chat:Conversation)->some View {
        if let i=chats.firstIndex(where:{$0.id==chat.id}) {
            Button {chats[i].pinned.toggle()} label:{Label(chat.pinned ? "Открепить":"Закрепить",systemImage:chat.pinned ? "pin.slash":"pin")}
            Button {newTitle=chat.name;rename=chat.id} label:{Label("Переименовать",systemImage:"pencil")}
            Menu("В проект") {
                ForEach(projects,id:\.self){ p in Button(p){chats[i].project=p;if selected==chat.id{selectedProject=p}} }
                Button("Без проекта"){chats[i].project=nil;if selected==chat.id{selectedProject=nil}}
            }
            Button {chats[i].archived=true;if selected==chat.id{fresh()}} label:{Label("В архив",systemImage:"archivebox")}
            Button(role:.destructive){pendingDelete=chat.id} label:{Label("Удалить",systemImage:"trash")}
        }
    }
    var conversation:some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:20) {
                    ForEach(active?.lines ?? []) { line in
                        message(line).transition(.opacity.combined(with:.move(edge:.bottom)))
                    }
                    if thinking {Pulse().frame(height:24)}
                    Color.clear.frame(height:1).id("end")
                }.padding(.horizontal,21).padding(.top,19)
            }.scrollDismissesKeyboard(.interactively)
             .overlay {
                if active==nil && !voice && !focused {
                    VStack(spacing:13){
                        if ephemeral {Glyph("chat-bubble-dashed","bubble.left",36)}
                        Text(ephemeral ? "Временный чат":"Чем могу помочь?").font(.title2.weight(.semibold)).tracking(-0.7)
                        if ephemeral {Text("Чат исчезнет, когда вы его закроете.").font(.subheadline).foregroundStyle(.secondary)}
                    }.multilineTextAlignment(.center).padding(18).transition(.opacity)
                }
             }
             .simultaneousGesture(TapGesture().onEnded{focused=false})
             .onChange(of:active?.lines.last?.id) {_,_ in withAnimation(ease){proxy.scrollTo("end",anchor:.bottom)}}
             .onChange(of:thinking){_,_ in withAnimation(ease){proxy.scrollTo("end",anchor:.bottom)}}
             .onChange(of:focused){_,f in if f {withAnimation(ease){proxy.scrollTo("end",anchor:.bottom)}}}
        }.animation(ease,value:focused)
    }
    func message(_ line:Line)->some View {
        VStack(alignment:line.mine ? .trailing:.leading,spacing:7) {
            if let n=line.photo {
                Button {galleryIndex=n;showPage(.images)} label:{Illustration(index:n).frame(maxWidth:line.mine ? 160:266)}
            }
            if !line.text.isEmpty {
                let displayed = previewText(line)
                let rich = try? AttributedString(markdown:displayed,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))
                Text(line.mine ? AttributedString(line.text) : rich ?? AttributedString(displayed))
                    .font(.body).lineSpacing(4).textSelection(.enabled)
                    .foregroundStyle(line.mine ? promptInk : Color.primary)
                    .padding(.horizontal,line.mine ? 15:0).padding(.vertical,line.mine ? 9:0)
                    .background(line.mine ? promptFill:.clear,in:RoundedRectangle(cornerRadius:20))
                    .contextMenu {
                        Button {copy(previewText(line))} label:{Label("Копировать",systemImage:"doc.on.doc")}
                        if line.mine {
                            Button {edit(line)} label:{Label("Изменить",systemImage:"pencil")}
                        }
                        if !ephemeral {
                            Button { if saved.contains(line.id){saved.remove(line.id)} else {saved.insert(line.id)} }
                                label:{Label(saved.contains(line.id) ? "Убрать из библиотеки":"В библиотеку",systemImage:"bookmark")}
                        }
                    }
            }
            if !line.mine {actions(line)}
        }.padding(.leading,line.mine ? 30:0).frame(maxWidth:.infinity,alignment:line.mine ? .trailing:.leading)
    }
    var promptFill:Color {
        if accent != "Синий" {return accentColor.opacity(0.13)}
        return scheme == .dark ? Color(red:0.075,green:0.17,blue:0.31):Color(red:0.915,green:0.953,blue:0.995)
    }
    var promptInk:Color {
        if accent != "Синий" {return .primary}
        return scheme == .dark ? Color(red:0.80,green:0.87,blue:1):Color(red:0.105,green:0.33,blue:0.68)
    }
    func copy(_ value:String){UIPasteboard.general.string=value;notify("Скопировано")}
    func edit(_ line:Line) {
        guard line.mine, let i=chats.firstIndex(where:{$0.id==selected}),
              let j=chats[i].lines.firstIndex(where:{$0.id==line.id}) else { return }
        stop()
        let removed=chats[i].lines[j...]
        for item in removed {
            alternative.remove(item.id)
            saved.remove(item.id)
        }
        chats[i].lines.removeSubrange(j...)
        draft=line.text;photo=line.photo;tool="";focused=true
    }
    func action(_ name:String,_ sf:String,_ title:String,_ tap:@escaping ()->Void)->some View {
        Button(action:tap){Glyph(name,sf,18).frame(width:44,height:44)}.accessibilityLabel(title)
    }
    func previewText(_ line:Line) -> String {
        guard alternative.contains(line.id) else {return line.text}
        if line.text.contains("Сен") {return "Основателями Парижа считают паризиев. Это кельтское племя жило на берегах Сены ещё до прихода римлян."}
        if line.text.contains("свету") {return "Попробуй снять один и тот же пейзаж в разную погоду. Оставь камеру на одной высоте, чтобы при сравнении изменялся только свет."}
        if line.text.contains("цели") {return "Поставь главное дело на начало недели. Оставь пятницу свободной для подведения итогов."}
        return "Это второй вариант демонстрационного ответа. Нажмите ещё раз, чтобы вернуться к первому."
    }
    func actions(_ line:Line)->some View {
        HStack(spacing:0){
            action("square-on-square","doc.on.doc","Копировать"){copy(previewText(line))}
            action("speaker-sound-wave-2","speaker.wave.2","Озвучка"){showPage(.audio)}
            ForEach([1,-1],id:\.self){value in
                let key = (value==1 ? "thumb-up":"thumb-down")+(line.feedback==value ? "-fill":"")
                action(key,value==1 ? "hand.thumbsup":"hand.thumbsdown",value==1 ? "Нравится":"Не нравится"){
                    if let i=chats.firstIndex(where:{$0.id==selected}),let j=chats[i].lines.firstIndex(where:{$0.id==line.id}) {
                        chats[i].lines[j].feedback = line.feedback==value ? 0:value
                    }
                }
            }
            action("arrows-clockwise-rotate-lg","arrow.triangle.2.circlepath","Другой вариант") {
                withAnimation(ease){
                    if alternative.contains(line.id) {alternative.remove(line.id)}
                    else {alternative.insert(line.id)}
                }
            }
            action("arrow-up-open-base","square.and.arrow.up","Поделиться"){showPage(.share)}
        }.padding(.leading,-6).foregroundStyle(.secondary)
    }
    func send() {
        guard !thinking, !text.isEmpty || photo != nil else {return}
        let body=text, preview=photo,option=tool
        if selected==nil {
            let c=Conversation(name:body.isEmpty ? "Изображение":String(body.prefix(45)),lines:[],project:selectedProject)
            chats.insert(c,at:0);selected=c.id
        }
        guard let index=chats.firstIndex(where:{$0.id==selected}) else{return}
        let id=chats[index].id
        withAnimation(ease){
            chats[index].lines.append(Line(true,body,photo:preview))
            draft="";photo=nil;tool="";thinking=true
        }
        focused=false
        response=Task {
            try? await Task.sleep(for:.milliseconds(950))
            guard !Task.isCancelled, let i=chats.firstIndex(where:{$0.id==id}) else{return}
            let line:Line
            if option=="Создать изображение" {line=Line(false,"",photo:chats[i].lines.count%6)}
            else if body.localizedCaseInsensitiveContains("Париж") {line=Line(false,Conversation.samples[0].lines[1].text)}
            else {line=Line(false,"**Пример ответа**\n\nЗдесь появится ответ Doppiko. В этой версии можно проверить оформление, меню и анимации. Сообщение осталось на устройстве.")}
            withAnimation(ease){thinking=false;chats[i].lines.append(line)}
        }
    }
    var composer:some View {
        VStack(spacing:7){
            if voice {
                Orb(paused:muted).transition(.opacity.combined(with:.scale))
                    .accessibilityLabel("Предпросмотр голосового режима")
            }
            HStack(alignment:.bottom,spacing:10){
                VStack(alignment:.leading,spacing:0) {
                    if photo != nil || !tool.isEmpty{
                        HStack {
                            if let n=photo {Illustration(index:n).frame(width:54,height:60)}
                            Text(tool).lineLimit(1).font(.subheadline).foregroundStyle(accentColor)
                            Spacer()
                            Button {photo=nil;tool=""} label:{Glyph("xmark-circle","xmark.circle",20).frame(width:44,height:44)}
                                .accessibilityLabel("Убрать вложения")
                        }.padding(.horizontal,12).padding(.top,8)
                    }
                    if dictating {waveform} else {input}
                }.padding(.vertical,2).padding(.leading,3).padding(.trailing,6)
                 .panel(RoundedRectangle(cornerRadius: (photo != nil || !tool.isEmpty || draft.count>35) ? 20:24))
                if voice {
                    Button {muted.toggle()} label:{
                        Glyph(muted ? "microphone-slash":"microphone",muted ? "mic.slash":"mic",22).frame(width:46,height:46)
                    }.panel(Circle()).accessibilityLabel(muted ? "Включить":"Отключить")
                    Button {voice=false;muted=false} label:{
                        Glyph("xmark-lg","xmark",22).foregroundStyle(Color(uiColor:.systemBackground)).frame(width:47,height:47).background(.primary,in:Circle())
                    }.accessibilityLabel("Закрыть голосовой режим")
                }
            }
        }.padding(.horizontal,voice ? 22:30).padding(.bottom,7)
        .animation(ease,value:voice).animation(ease,value:dictating).animation(ease,value:photo)
        .animation(ease,value:tool).animation(ease,value:thinking)
    }
    var input:some View {
        HStack(alignment:.bottom,spacing:0){
            Button {showPage(.tools)} label:{Glyph("plus-lg","plus",25).frame(width:44,height:44)}.accessibilityLabel("Инструменты")
            TextField("Спросите Doppiko",text:$draft,axis:.vertical)
                .focused($focused).lineLimit(1...6).padding(.vertical,11).frame(minHeight:44)
                .onChange(of:focused){_,v in if v {voice=false}}
            if !voice {
                if text.isEmpty && !thinking && photo==nil {
                    Button {focused=false;dictating=true;start=Date()} label:{Glyph("microphone","mic",24).frame(width:44,height:44)}
                    .accessibilityLabel("Демонстрация диктовки")
                }
                let canSend = !text.isEmpty || photo != nil
                Button {
                    if thinking {stop()}
                    else if canSend {send()}
                    else {focused=false;voice=true;muted=false}
                } label:{
                    ZStack {
                        Circle().fill(accentColor)
                        if thinking {RoundedRectangle(cornerRadius:3).fill(.white).frame(width:13,height:13)}
                        else {Glyph(canSend ? "arrow-up-lg":"voice",canSend ? "arrow.up":"waveform",22).foregroundStyle(.white).id(canSend).transition(.scale.combined(with:.opacity))}
                    }.frame(width:32,height:32).frame(width:44,height:44)
                }.accessibilityLabel(thinking ? "Остановить":canSend ? "Отправить":"Голосовой режим")
                 .animation(ease,value:canSend)
            }
        }
    }
    var waveform:some View {
        HStack(spacing:5){
            Button {dictating=false} label:{Glyph("xmark-lg","xmark").frame(width:44,height:44)}.accessibilityLabel("Отменить")
            TimelineView(.animation(minimumInterval:1/30,paused:reduced)) { tick in
                Canvas { context,size in
                    let time=tick.date.timeIntervalSince(start)
                    for j in 0..<Int(size.width/4) {
                        let h=3+21*abs(sin(Double(j)*0.3+time*3)*cos(Double(j)*0.6-time*4))
                        context.fill(Path(roundedRect:CGRect(x:CGFloat(j*4),y:(size.height-h)/2,width:2.4,height:h),cornerRadius:1.2),with:.color(.primary))
                    }
                }
            }.frame(height:32)
            Button {dictating=false;draft="Кто основал Париж?";focused=true} label:{
                Glyph("checkmark-lg","checkmark",20).foregroundStyle(.white).frame(width:32,height:32).frame(width:44,height:44).background(accentColor,in:Circle())
            }.accessibilityLabel("Вставить пример")
        }.frame(height:44)
    }
}
struct Pulse:View {
    @Environment(\.accessibilityReduceMotion) var reduced
    @State private var startedAt=Date()
    var body:some View {
        TimelineView(.animation(minimumInterval:1/30,paused:reduced)) { tick in
            let phase=reduced ? 0 : tick.date.timeIntervalSince(startedAt)*Double.pi*2
            Circle().fill(.primary).frame(width:13,height:13)
                .scaleEffect(reduced ? 1 : 0.76+0.24*(0.5+0.5*sin(phase)))
        }.accessibilityLabel("Doppiko готовит ответ")
    }
}
