import SwiftUI

@main
struct DoppikoPhoneApp: App {
    @State private var connected = false
    @State private var request = ""

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color(red: 0.035, green: 0.04, blue: 0.055).ignoresSafeArea()
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "sparkle")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white)
                        Text("Doppiko").font(.system(size: 20, weight: .semibold))
                        Spacer()
                        Circle().fill(connected ? .green : .gray.opacity(0.65)).frame(width: 7, height: 7)
                        Text(connected ? "Mac подключён" : "Mac не подключён")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(.horizontal, 22).padding(.top, 16)

                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: connected ? "macbook.and.iphone" : "laptopcomputer")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.white.opacity(0.85))
                        Text(connected ? "Готов помочь на Mac" : "Подключите Doppiko на Mac")
                            .font(.system(size: 21, weight: .medium))
                        Text(connected ? "Скажите задачу или отправьте её сообщением." : "Телефон и Mac должны быть в одной сети.")
                            .font(.system(size: 15)).foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                    }
                    Spacer()

                    HStack(alignment: .bottom, spacing: 12) {
                        TextField("Поручить Mac…", text: $request, axis: .vertical)
                            .lineLimit(1...4).padding(14)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 24))
                        Button { } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(width: 48, height: 48)
                                .background(.white, in: Circle())
                        }
                        .disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !connected)
                    }
                    .padding(.horizontal, 18).padding(.bottom, 14)
                }
                .foregroundStyle(.white)
            }
            .preferredColorScheme(.dark)
        }
    }
}
