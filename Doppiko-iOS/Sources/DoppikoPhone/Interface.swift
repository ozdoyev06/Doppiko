import SwiftUI
import UIKit

// All state in this target is confined to the current demo session.
struct Line: Identifiable {
    let id = UUID()
    let mine: Bool
    var text: String
    var photo: Int?
    var feedback = 0
    init(_ mine: Bool, _ text: String, photo: Int? = nil) {
        self.mine = mine
        self.text = text
        self.photo = photo
    }
}
struct Conversation: Identifiable {
    let id = UUID()
    var name: String
    var lines: [Line]
    var pinned = false
    var archived = false
    var project: String?
    static let samples = [
        Conversation(name:"История Парижа", lines:[
            Line(true, "Кто основал Париж?"),
            Line(false, "История Парижа начинается с паризиев, кельтского племени, которое обосновалось на берегах Сены примерно в III веке до нашей эры. В 52 году до нашей эры римляне завоевали эти земли и построили город Лютецию.\n\nСо временем город стали называть Парижем в честь паризиев. При короле Хлодвиге I, около 508 года, он стал столицей Франкского государства.")
        ]),
        Conversation(name:"Идеи для проекта", lines:[
            Line(true,"Придумай идею для фотосерии"),
            Line(false,"**Один вид, четыре времени суток**\n\nВыбери точку, откуда виден горизонт. Вернись туда на рассвете, днём, на закате и вечером. Сохрани композицию и дай свету рассказать историю.",photo:0)
        ], project:"Фотография"),
        Conversation(name:"План на неделю", lines:[
            Line(true,"Помоги спланировать неделю"),
            Line(false,"Начни с одной цели и оставь время на непредвиденные дела.\n\n**Понедельник** — выбери три приоритета.\n\n**Вторник и среда** — выдели утро для самой сложной задачи.\n\n**Четверг** — проверь результат.\n\n**Пятница** — подведи итоги.")
        ])
    ]
}
enum Page: String, Identifiable, CaseIterable {
    case images = "Изображения", library = "Библиотека", projects = "Проекты", plugins = "Приложения"
    case codex = "Codex", scheduled = "Задачи", more = "Больше", settings = "Настройки"
    case tools = "Инструменты", share = "Поделиться", model = "Модель", audio = "Голос", archive = "Архив"
    var id: String { rawValue }
    static let navigation: [Page] = [.images,.library,.projects,.plugins,.codex,.scheduled,.more]
    var symbol: String {
        switch self {
        case .images:return "photo.on.rectangle"
        case .library:return "books.vertical"
        case .projects:return "folder"
        case .plugins:return "puzzlepiece.extension"
        case .codex:return "chevron.left.forwardslash.chevron.right"
        case .scheduled:return "clock"
        default:return "ellipsis"
        }
    }
    var key: String { String(describing:self) }
}
struct DemoTask: Identifiable {
    let id = UUID()
    var title: String
    var time: Date = .now
    var enabled = true
}
enum Art {
    static let root = Bundle.main.bundleURL.appendingPathComponent("Interface")
    static let cache = NSCache<NSString,UIImage>()
    static func image(_ key:String) -> UIImage? {
        if let hit = cache.object(forKey:key as NSString) { return hit }
        guard let img = UIImage(contentsOfFile:root.appendingPathComponent(key+".png").path) else { return nil }
        cache.setObject(img,forKey:key as NSString)
        return img
    }
    private static func rgba(_ data:Data,_ index:Int,_ n:Int) -> Data {
        var bytes = Data(count:n*4)
        bytes.withUnsafeMutableBytes { (ptr:UnsafeMutableRawBufferPointer) in
            for i in 0..<n { ptr[4*i+3]=data[index*n+i] }
        }
        return bytes
    }
    static func frame(_ key:String,_ index:Int) -> UIImage? {
        let id = "\(key).\(index)" as NSString
        if let hit = cache.object(forKey:id) { return hit }
        let n = 120*120
        guard let data = try? Data(contentsOf:root.appendingPathComponent("sidebar-"+key+".alpha"),options:.mappedIfSafe),
              data.count == 40*n, (0..<40).contains(index),
              let provider = CGDataProvider(data: rgba(data,index,n) as CFData),
              let mask = CGImage(width:120,height:120,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:480,
                     space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                     provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else { return nil }
        let result = UIImage(cgImage:mask,scale:3,orientation:.up).withRenderingMode(.alwaysTemplate)
        cache.setObject(result,forKey:id)
        return result
    }
}
struct Glyph: View {
    let key:String, fallback:String
    var size:CGFloat
    init(_ key:String,_ fallback:String,_ size:CGFloat = 22) { self.key=key;self.fallback=fallback;self.size=size }
    var body:some View {
        Group {
            if let img=Art.image(key) { Image(uiImage:img).renderingMode(.template).resizable().scaledToFit() }
            else { Image(systemName:fallback).font(.system(size:size*0.84,weight:.medium)) }
        }.frame(width:size,height:size).accessibilityHidden(true)
    }
}
struct SidebarGlyph: View {
    let page:Page
    let active:Bool
    let delay:Int
    @Environment(\.accessibilityReduceMotion) var reduced
    @State private var index=39
    var body:some View {
        Group {
            if let img=Art.frame(page.key,index) {
                Image(uiImage:img).renderingMode(.template).resizable().scaledToFit()
            } else { Image(systemName:page.symbol).font(.system(size:20)) }
        }.frame(width:24,height:24).task(id:active && !reduced) {
            index=39
            guard active && !reduced else {return}
            try? await Task.sleep(for:.milliseconds(delay))
            let start=Date()
            while !Task.isCancelled {
                index=min(39,max(0,Int(Date().timeIntervalSince(start)*60)))
                if index==39 {break}
                try? await Task.sleep(for:.milliseconds(16))
            }
        }.accessibilityHidden(true)
    }
}
extension View {
    @ViewBuilder func panel<S:Shape>(_ shape:S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26,*) {
            glassEffect(.regular.interactive(),in:shape)
        } else {softPanel(shape)}
        #else
        softPanel(shape)
        #endif
    }
    func softPanel<S:Shape>(_ shape:S) -> some View {
        background(.regularMaterial,in:shape)
            .overlay(shape.stroke(.primary.opacity(0.055),lineWidth:0.5))
            .shadow(color:.black.opacity(0.12),radius:14,y:3)
    }
}
struct Touch:ButtonStyle {
    @Environment(\.accessibilityReduceMotion) var reduce
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduce ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.74 : 1)
            .animation(reduce ? nil : .timingCurve(0.25,0.1,0.25,1,duration:0.24),value:configuration.isPressed)
    }
}
struct Orb:View {
    let paused:Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body:some View {
        TimelineView(.animation(minimumInterval:1/30,paused:reduce || paused)) { t in
            let phase = paused || reduce ? 0 : t.date.timeIntervalSinceReferenceDate*2
            ZStack {
                if let image=Art.image("orb-art") {Image(uiImage:image).resizable().scaledToFit()}
                else {Circle().fill(LinearGradient(colors:[.indigo,.blue,.white],startPoint:.top,endPoint:.bottom))}
                Ellipse().fill(.white.opacity(0.75)).blur(radius:9).frame(width:98,height:36)
                    .offset(y:26+6*sin(phase)).rotationEffect(.degrees(15*cos(phase)))
            }.frame(width:76,height:76).clipShape(Circle())
             .saturation(paused ? 0 : 1).scaleEffect(1+0.045*sin(phase))
             .shadow(color:.blue.opacity(0.14),radius:12,y:5)
        }.frame(height:100)
    }
}
struct Illustration: View {
    static let names=["Синий час","Закат в горах","Утренний туман","Ночное небо","Вулканы","Ледник"]
    let index:Int
    var body:some View {
        Canvas { context,size in
            let sets:[[Color]]=[
                [.indigo,.cyan,.white,.blue],[.purple,.orange,.yellow,.red],
                [.teal,.mint,.white,.green],[.black,.indigo,.purple,.blue],
                [.red,.orange,.yellow,.brown],[.blue,.cyan,.white,.indigo]]
            let c=sets[index%sets.count], w=size.width,h=size.height
            let box=CGRect(origin:.zero,size:size)
            context.fill(Path(box),with:.linearGradient(Gradient(colors:Array(c.prefix(3))),startPoint:.zero,endPoint:CGPoint(x:0,y:h*0.76)))
            let r=w*0.115,x=w*(index%2==0 ? 0.67:0.33),y=h*0.34
            context.fill(Path(ellipseIn:CGRect(x:x-r,y:y-r,width:r*2,height:r*2)),with:.color(.white.opacity(0.92)))
            for k in 0..<7 {
                var ridge=Path();ridge.move(to:CGPoint(x:0,y:h))
                for j in 0...150 {
                    let f=Double(j)/150
                    let p=Double(k+index*5)
                    let a=sin(f*6+p)*0.08+cos(f*11+p*1.5)*0.035
                    let b=sin(f*36+p*4)*0.013+sin(f*120+p)*0.004
                    ridge.addLine(to:CGPoint(x:w*f,y:h*(0.46+0.089*Double(k)+a+b)))
                }
                ridge.addLine(to:CGPoint(x:w,y:h));ridge.closeSubpath()
                context.fill(ridge,with:.color(c[3].opacity(0.2+Double(k)*0.11)))
                context.fill(ridge,with:.color(.black.opacity(Double(k)*0.083)))
            }
        }.aspectRatio(0.86,contentMode:.fit).clipShape(RoundedRectangle(cornerRadius:19))
        .accessibilityLabel(Self.names[index])
    }
}

extension Studio {
    @ViewBuilder func panelPage(_ p:Page)->some View {
        Group {
            switch p {
            case .images: imagesPage
            case .library: libraryPage
            case .projects: projectsPage
            case .plugins: appsPage
            case .codex: codePage
            case .scheduled: schedulePage
            case .more: morePage
            case .settings: settingsPage
            case .tools: toolsPage
            case .share: sharePage
            case .model: modelsPage
            case .audio: voicePage
            case .archive: archivePage
            }
        }
        .navigationTitle(p.rawValue).navigationBarTitleDisplayMode(.inline)
    }
    func attach(_ n:Int){
        photo=n;galleryIndex=nil;slide(false);focusAfterSheetDismissal=true;page=nil
    }
    func setTool(_ name:String) {
        slide(false);tool=name;focusAfterSheetDismissal=true;page=nil
    }
    var toolsPage:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:8){
                HStack(spacing:12){
                    ForEach(["Камера","Фото","Файлы"],id:\.self){ name in
                        Button {
                            if name=="Фото" {sheetPath.append(Page.images)}
                            else if name=="Файлы" {sheetPath.append(Page.library)}
                            else {galleryIndex=0;sheetPath.append(Page.images)}
                        } label:{
                            VStack(spacing:9){
                                Image(systemName:name=="Камера" ? "camera": name=="Фото" ? "photo":"folder").font(.title2)
                                Text(name).font(.subheadline)
                            }.frame(maxWidth:.infinity,minHeight:84).background(.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:19))
                        }
                    }
                }.padding(.bottom,9)
                toolRow("Создать изображение","photo","photo")
                toolRow("Поиск в интернете","globe","globe")
                toolRow("Глубокое исследование","magnifying-glass-lg","magnifyingglass")
                toolRow("Учёба и обучение","book-open","book")
                toolRow("Режим агента","agent","cursorarrow")
                Button {sheetPath.append(Page.plugins)} label:{Label("Приложения",systemImage:"square.grid.2x2").frame(minHeight:46)}
                Text("Демонстрация • Фото и файлы из примеров").font(.footnote).foregroundStyle(.secondary)
            }.padding(20)
        }.buttonStyle(Touch())
    }
    func toolRow(_ name:String,_ key:String,_ sf:String)->some View {
        Button {setTool(name)} label:{
            HStack(spacing:15) {Glyph(key,sf,23);Text(name);Spacer();if tool==name {Image(systemName:"checkmark")}}
                .frame(minHeight:44)
        }
    }
    var imagesPage:some View {
        ScrollView {
            if let n=galleryIndex {
                VStack(spacing:18){
                    Illustration(index:n).frame(maxWidth:440)
                    Text(Illustration.names[n]).font(.headline)
                    Button("Добавить в чат"){attach(n)}.buttonStyle(.borderedProminent).tint(accentColor)
                    Button("Все изображения"){galleryIndex=nil}
                }.padding()
            } else {
                LazyVGrid(columns:[GridItem(.adaptive(minimum:145),spacing:10)],spacing:10){
                    ForEach(0..<6,id:\.self){i in
                        Button {withAnimation(ease){galleryIndex=i}} label:{Illustration(index:i)}
                    }
                }.padding(14)
                Button {setTool("Создать изображение")} label:{Label("Создать изображение",systemImage:"plus")}
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }.onDisappear {galleryIndex=nil}
    }
    var libraryPage:some View {
        List {
            Section("Изображения") {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(0..<6,id:\.self){i in
                            Button {galleryIndex=i;sheetPath.append(Page.images)} label:{Illustration(index:i).frame(width:90)}
                        }
                    }
                }.scrollIndicators(.hidden).buttonStyle(.plain)
            }
            Section("Файлы · примеры"){
                ForEach(["Маршрут.pdf","Заметки.txt","Расписание.csv"],id:\.self){name in
                    Button {setTool(name)} label:{Label(name,systemImage:"doc.text")}
                }
            }
            Section("Сохранённые ответы"){
                let items=chats.flatMap { $0.lines }.filter {saved.contains($0.id)}
                if items.isEmpty {Text("Удерживайте ответ в чате и выберите «В библиотеку».").foregroundStyle(.secondary)}
                ForEach(items){item in
                    Button { if let chat=chats.first(where:{$0.lines.contains(where:{$0.id==item.id})}){open(chat.id)} } label:{Text(item.text).lineLimit(3)}
                }
            }
        }
    }
    var projectsPage:some View {
        List {
            Section {
                HStack {
                    TextField("Название проекта",text:$newProject)
                    let name=newProject.trimmingCharacters(in:.whitespacesAndNewlines)
                    Button {projects.insert(name,at:0);newProject=""} label:{Image(systemName:"plus.circle.fill").font(.title2)}
                        .disabled(name.isEmpty || projects.contains(name)).accessibilityLabel("Создать проект")
                }
            }
            ForEach(projects,id:\.self){name in
                Section(name){
                    Button {open(nil,project:name)} label:{Label("Новый чат",systemImage:"square.and.pencil")}
                    ForEach(chats.filter{$0.project==name && !$0.archived}){chat in Button(chat.name){open(chat.id)}}
                    Menu("Добавить чат") {
                        ForEach(chats.filter{!$0.archived && $0.project != name && !(ephemeral && $0.id==selected)}) { c in
                            Button(c.name){if let i=chats.firstIndex(where:{$0.id==c.id}){chats[i].project=name;if c.id==selected {selectedProject=name}}}
                        }
                    }.disabled(chats.allSatisfy{$0.archived || $0.project==name || (ephemeral && $0.id==selected)})
                }
            }
        }
    }
    var appsPage:some View {
        List {
            Section {
                ForEach(["Google Drive","Gmail","Календарь","GitHub","Notion"],id:\.self){app in
                    Button {
                        if integrations.contains(app){integrations.remove(app)} else {integrations.insert(app)}
                    } label:{
                        HStack {
                            Image(systemName:app=="Gmail" ? "envelope":app=="Календарь" ? "calendar":app=="GitHub" ? "chevron.left.forwardslash.chevron.right":"folder").frame(width:32,height:38)
                            Text(app);Spacer()
                            Image(systemName:integrations.contains(app) ? "checkmark.circle.fill":"plus.circle")
                                .foregroundStyle(integrations.contains(app) ? accentColor:.secondary)
                        }
                    }
                }
            } footer:{Text("Демо выбора приложений. Вход в аккаунты и обмен данными отключены.")}
            if !integrations.isEmpty {Button("Добавить в чат"){setTool(integrations.sorted().joined(separator:", "))}}
        }
    }
    var codePage:some View {
        List {
            Section {
                TextField("Опишите задачу",text:$codeDraft,axis:.vertical).lineLimit(2...6)
                Button("Добавить в список"){codeTasks.insert(codeDraft,at:0);codeDraft=""}.disabled(codeDraft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            } footer:{Text("Предпросмотр Codex. Код не запускается.")}
            Section("Задачи"){
                ForEach(codeTasks.indices,id:\.self){ i in
                    NavigationLink {
                        List {
                            Text(codeTasks[i]).font(.headline)
                            Label("Черновик",systemImage:"circle.dashed")
                            Button("Открыть в чате"){
                                let text=codeTasks[i]
                                fresh();draft=text;focusAfterSheetDismissal=true
                            }
                        }.navigationTitle("Задача")
                    } label: {Label(codeTasks[i],systemImage:"chevron.left.forwardslash.chevron.right")}
                }
            }
        }
    }
    var schedulePage:some View {
        List {
            Section {
                TextField("Новая задача",text:$taskTitle)
                DatePicker("Время",selection:$taskTime,displayedComponents:.hourAndMinute)
                Button("Добавить"){tasks.insert(DemoTask(title:taskTitle,time:taskTime),at:0);taskTitle=""}
                    .disabled(taskTitle.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            } footer:{Text("Задачи существуют только в демоверсии. Уведомления не отправляются.")}
            Section("Расписание") {
                ForEach($tasks){$item in
                    Toggle(isOn:$item.enabled) {
                        VStack(alignment:.leading){Text(item.title);Text(item.time,style:.time).font(.footnote).foregroundStyle(.secondary)}
                    }
                }.onDelete{tasks.remove(atOffsets:$0)}
            }
        }
    }
    var morePage:some View {
        List {
            Button {open(nil,temp:true)} label:{Label("Временный чат",systemImage:"bubble.left")}
            ForEach([Page.model,.archive,.settings]){p in NavigationLink(p.rawValue,value:p)}
            Button {page=nil;slide(false);voice=true;muted=false} label:{Label("Голосовой режим",systemImage:"waveform")}
        }
    }
    var archivePage:some View {
        List {
            if !chats.contains(where:{$0.archived}) {ContentUnavailableView("Архив пуст",systemImage:"archivebox")}
            ForEach(chats.filter{$0.archived}){chat in
                Button {if let i=chats.firstIndex(where:{$0.id==chat.id}){chats[i].archived=false;open(chat.id)}}
                label:{Label("Восстановить · "+chat.name,systemImage:"arrow.uturn.backward")}
            }
        }
    }
    var modelsPage:some View {
        List {
            Section {
                ForEach(["Авто","Быстрый","Размышление","Pro"],id:\.self){value in
                    Button {mode=value;page=nil} label:{
                        HStack {Text(value); Spacer();if mode==value {Image(systemName:"checkmark").foregroundStyle(accentColor)}}.frame(minHeight:44)
                    }
                }
            } footer:{Text("В демоверсии ответы подготовлены заранее.")}
        }
    }
    var voicePage:some View {
        List {
            Picker("Голос",selection:$voiceName){ForEach(["Marin","Cedar","Coral","Ash","Sage"],id:\.self){Text($0)}}
            Slider(value:$voiceSpeed,in:0.5...2,step:0.1){Text("Скорость")}
            Text("Темп · "+String(format:"%.1f×",voiceSpeed)).font(.footnote)
            Button("Показать голосовой режим"){page=nil;slide(false);voice=true;muted=false}
            Text("Предпросмотр без записи и воспроизведения звука.").foregroundStyle(.secondary).font(.footnote)
        }
    }
    var settingsPage:some View {
        List {
            Section {
                HStack{
                    Glyph("person","person",26).frame(width:44,height:44).background(.quaternary,in:Circle())
                    TextField("Профиль",text:$nickname)
                }
            } footer:{Text(versionCaption)}
            Section("Оформление"){
                Picker("Тема",selection:$theme){ForEach(["Системная","Светлая","Тёмная"],id:\.self){Text($0)}}
                Picker("Акцент",selection:$accent){ForEach(["Синий","Зелёный","Фиолетовый","Розовый","Оранжевый"],id:\.self){Text($0)}}
                Toggle("Тактильный отклик",isOn:$haptics)
            }
            Section("Персонализация") {
                NavigationLink("Инструкции"){
                    Form { TextField("Как должен отвечать Doppiko?",text:$custom,axis:.vertical).lineLimit(4...12) }.navigationTitle("Инструкции")
                }
                Toggle("Память",isOn:$memory)
                ForEach([Page.model,.audio,.plugins,.archive]){p in NavigationLink(p.rawValue,value:p)}
            }
        }
    }
    var sharePage:some View {
        let message=active?.lines.map{$0.text}.filter{ !$0.isEmpty }.joined(separator:"\n\n") ?? ""
        return VStack(spacing:20){
            Glyph("arrow-up-open-base","square.and.arrow.up",40)
            Text(active?.name ?? "Новый чат").font(.title2.bold())
            Text(message.isEmpty ? "В этом чате пока нет сообщений.":"Предпросмотр. Публичная ссылка не создаётся.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Скопировать текст чата"){copy(message);page=nil}.disabled(message.isEmpty)
                .buttonStyle(.borderedProminent).tint(accentColor)
        }.padding(24)
    }
}
