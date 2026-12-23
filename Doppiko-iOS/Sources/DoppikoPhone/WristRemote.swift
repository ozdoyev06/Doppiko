import SwiftUI
import WatchConnectivity
import AVFoundation

@MainActor
final class WristRemote: NSObject, ObservableObject, WCSessionDelegate {
    @Published var camera = false
    weak var picker: UIImagePickerController?
    weak var chat: StandalonePhoneChat?
    weak var lastPhoto: UIImage?
    var photoID = UUID().uuidString
    var capture: ((String) -> Void)?

    func start(_ chat: StandalonePhoneChat) {
        self.chat = chat
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func openCamera() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera),
              ![.denied,.restricted].contains(AVCaptureDevice.authorizationStatus(for: .video)) else {
            chat?.showError("Разрешите доступ к камере в настройках iPhone")
            return
        }
        camera = true
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String:Any],
                             replyHandler: @escaping ([String:Any]) -> Void) {
        Task { @MainActor in
            func fail(_ text: String) { replyHandler(["error":text]) }
            guard let chat, !chat.busy else { return fail("iPhone занят") }
            let action = message["action"] as? String
            if action == "camera" || action == "snap" {
                guard UIApplication.shared.applicationState == .active else { return fail("Откройте Doppiko на iPhone") }
                if action == "camera" {
                    openCamera()
                    guard camera else { return fail("Проверьте доступ к камере") }
                    return replyHandler(["stage":"camera"])
                }
                guard camera, let picker, picker.view.window != nil, capture == nil,
                      AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return fail("Откройте камеру на iPhone") }
                capture = { [weak self] error in
                    guard error.isEmpty, let self, let image = chat.photo else { return fail(error) }
                    self.lastPhoto = image
                    self.photoID = UUID().uuidString
                    let k = 192 / max(image.size.width, image.size.height)
                    let size = CGSize(width:image.size.width*k, height:image.size.height*k)
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    let thumb = UIGraphicsImageRenderer(size:size,format:format).image { _ in
                        image.draw(in:CGRect(origin:.zero,size:size))
                    }
                    replyHandler(["stage":"photo","id":self.photoID,"thumb":thumb.jpegData(compressionQuality:0.6) ?? Data()])
                }
                picker.takePicture()
                timeout?.cancel()
                timeout = Task {
                    try? await Task.sleep(for: .seconds(8))
                    guard !Task.isCancelled else { return }
                    self.finish("Нет снимка. Проверьте iPhone")
                }
                return
            }
            guard action == "ask", let id = message["model"] as? String, let model = ChatModel(rawValue:id),
                  Self.hasKey else { return fail("Проверьте ключ OpenAI на iPhone и разблокируйте его") }
            let photo = message["photo"] as? Bool == true
            if photo && (chat.photo == nil || chat.photo !== lastPhoto || message["id"] as? String != photoID) { return fail("Снимок отсутствует на iPhone") }
            let text = message["text"] as? String
            let audio = message["audio"] as? Data
            guard let answer = await chat.submit(text:text, audio:audio, wrist:model, includePhoto:photo) else {
                return fail(chat.error ?? "Нет ответа")
            }
            replyHandler(["answer":String(answer.text.prefix(10000))])
        }
    }
    private static var hasKey: Bool { StandalonePhoneChat.apiKey() != nil }
    private var timeout: Task<Void,Never>?
    func finish(_ error: String) {
        timeout?.cancel()
        let callback = capture
        capture = nil
        callback?(error)
    }
}

struct CameraView: UIViewControllerRepresentable {
    let remote: WristRemote
    func makeCoordinator() -> Coordinator { Coordinator(remote) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        remote.picker = picker
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    @MainActor final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let remote: WristRemote
        init(_ remote: WristRemote) { self.remote = remote }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            remote.finish("Съёмка отменена")
            remote.camera = false
        }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey:Any]) {
            defer { remote.camera = false }
            guard let photo = info[.originalImage] as? UIImage else { return remote.finish("Ошибка фото") }
            let scale = min(1, 1600 / max(photo.size.width, photo.size.height))
            let size = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            remote.chat?.photo = UIGraphicsImageRenderer(size:size, format:format).image { _ in
                photo.draw(in: CGRect(origin:.zero, size:size))
            }
            remote.finish("")
        }
    }
}
