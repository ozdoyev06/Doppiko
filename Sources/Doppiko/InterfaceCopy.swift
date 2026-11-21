import Foundation

/// Translate application-authored status text only. User messages, model
/// replies, document text and unknown system details remain untouched.
@MainActor
extension AppModel {
    func runtimeCopy(_ value: String) -> String {
        if profile.language == .russian {
            let voiceCopy: [String: String] = [
                "The computer coordinates do not match the current screenshot. Inspect a fresh screen before acting.": "Координаты не соответствуют текущему снимку экрана. Действия не выполнены.",
                "The audio output changed or disconnected.": "Не удалось восстановить звук. Проверьте выбранные динамики или наушники; текст ответа сохранён.",
                "The audio output isn't ready.": "Звуковой выход пока недоступен. Проверьте выбранные динамики или наушники.",
                "Audio playback timed out.": "Воспроизведение звука не завершилось. Текст ответа сохранён.",
                "OpenAI returned no audio.": "OpenAI не вернул звук. Текст ответа сохранён.",
                "Voice activation is off": "Голосовой вызов выключен",
                "Starting voice activation": "Включаю голосовой вызов",
                "Preparing offline voice activation": "Подготовка локального распознавания",
                "Downloading offline voice activation (31 MB)": "Загрузка локальной модели — 31 МБ",
                "Say Doppiko to check voice activation": "Скажите «Доппико» для проверки",
                "Listening": "Слушаю команду",
                "Paused": "Приостановлено",
                "Allow microphone access before enabling voice activation.": "Разрешите доступ к микрофону в настройках macOS.",
                "Allow Speech Recognition for Doppiko in macOS Privacy & Security, then retry voice activation.": "Разрешите распознавание речи в macOS и нажмите «Повторить».",
                "Local voice activation is unavailable on this Mac. Use the keyboard shortcut.": "Локальный голосовой вызов недоступен. Используйте сочетание клавиш.",
                "Voice activation could not start the selected microphone.": "Не удалось включить выбранный микрофон.",
                "Voice activation stopped because the audio input changed or was interrupted.": "Голосовой вызов прерван. Проверьте микрофон и нажмите «Повторить».",
                "The microphone opened but supplied no audio for voice activation. Check the input device and try again.": "Микрофон не передаёт звук. Проверьте устройство и нажмите «Повторить».",
                "The voice command reached the 8 MB audio limit. Try a shorter command.": "Достигнут предел записи — 8 МБ. Сократите команду.",
                "Install the local voice activation model before using Doppiko wake detection.": "Установите модель локального распознавания «Доппико».",
                "The local voice activation model did not pass its integrity check. Reinstall the voice module.": "Модель распознавания повреждена. Переустановите голосовой модуль.",
                "The local voice activation worker could not start. Retry voice activation.": "Не удалось запустить распознавание. Нажмите «Повторить».",
                "The local voice activation worker returned an invalid response. Retry voice activation.": "Ошибка локального распознавания. Нажмите «Повторить».",
                "The local voice activation worker took too long. Retry voice activation.": "Локальное распознавание не ответило вовремя. Нажмите «Повторить»."
            ]
            return voiceCopy[value] ?? value
        }
        guard profile.language == .english else { return value }
        for issue in AICommandIssue.allCases {
            if value == issue.message.ru { return issue.message.en }
            if value == issue.message.ru + AICommandIssue.exhausted.ru { return issue.message.en + AICommandIssue.exhausted.en }
        }
        let copy: [String: String] = [
            "Исправляю команду": "Correcting the command",
            "Готов": "Ready", "Думаю": "Thinking", "Выполняю": "Working", "Отвечаю": "Speaking",
            "Нужна помощь": "Needs attention", "Остановлено": "Stopped",
            "Включаю микрофон": "Starting microphone", "Распознаю речь": "Transcribing",
            "Слушаю — говорите и показывайте курсором": "Listening",
            "Добавьте ключ OpenAI": "Add an OpenAI key", "Ключ сохранён": "Key saved",
            "Ключ сохранён в Keychain": "Key saved in Keychain",
            "Доступ к Mac настроен": "Mac access is ready",
            "Разрешите Doppiko доступ к микрофону в настройках macOS.": "Allow microphone access in macOS settings.",
            "Не удалось включить микрофон. Проверьте выбранное устройство ввода.": "Microphone unavailable. Check the input device in macOS.",
            "Микрофон не записал звук. Проверьте устройство ввода и уровень микрофона в настройках macOS.": "The microphone captured no sound. Check the input device and microphone level in macOS.",
            "На диске недостаточно места для записи голоса. Освободите место и повторите запись.": "Not enough disk space to record. Free some space and try again.",
            "Запись слишком короткая. Удерживайте Control + Option, пока говорите.": "Hold Control + Option while speaking.",
            "Запись отменена.": "Recording cancelled.",
            "Запись прервалась до отправки. Команда не отправлена; проверьте микрофон и повторите запись.": "Recording interrupted. Nothing was sent. Check the microphone and try again.",
            "Запись ещё не успела начаться. Удерживайте ⌃⌥ до индикатора «Слушаю».": "Wait for Listening before releasing Control + Option.",
            "Добавьте OpenAI API key в настройках.": "Add your OpenAI API key in Settings.",
            "Проверьте формат API key.": "Check the API key format.",
            "Не удалось открыть системный Keychain. Разрешите Doppiko доступ к ключу.": "Allow Doppiko to access its key in Keychain.",
            "OpenAI вернул ответ в неподдерживаемом формате. Уточните запрос.": "OpenAI returned an unsupported response. Try a clearer request.",
            "OpenAI не завершил ответ. Команды этого ответа не выполнены. Уточните следующий короткий шаг.": "OpenAI returned an incomplete response. No actions were run. Try a shorter next step.",
            "OpenAI не завершил обработку запроса. Команды этого ответа не выполнены. Попробуйте позже.": "OpenAI could not finish the request. No actions were run. Try again later.",
            "OpenAI остановил формирование ответа фильтром. Переформулируйте запрос.": "OpenAI stopped this response. Rephrase the request.",
            "OpenAI вернул некорректные параметры команды. Команды этого ответа не выполнены. Попробуйте более короткий шаг.": "OpenAI returned invalid action parameters. No actions were run. Try a shorter step.",
            "Озвучка OpenAI не завершилась. Текст ответа сохранён.": "Voice playback could not finish. The text is still available.",
            "OpenAI не ответил вовремя. Запрос остановлен.": "OpenAI timed out. The request stopped.",
            "Слишком большой запрос. Сократите текст или запись.": "The request is too large. Shorten the text or recording.",
            "OpenAI отклонил API key. Проверьте его в настройках.": "OpenAI rejected the key. Check it in Settings.",
            "У этого API key нет доступа к выбранной модели OpenAI.": "This key cannot access the selected OpenAI model.",
            "Выбранная модель или API недоступны для этого проекта OpenAI.": "This model or API is unavailable to your OpenAI project.",
            "OpenAI сообщает об исчерпанной квоте проекта. Проверьте billing и лимит проекта.": "Your OpenAI project has no remaining quota. Check billing and project limits.",
            "Контекст экрана выключен.": "Screen context is off.",
            "Контекст экрана отключён в Doppiko. Включите «Экран» в настройках приложения; повторно выдавать разрешение macOS не нужно.": "Screen context is off in Doppiko. Enable Screen in Settings; macOS permission does not need to be granted again.",
            "Не удалось получить изображение экрана.": "Could not capture the screen.",
            "Разрешите запись экрана для Doppiko в настройках macOS. После изменения разрешения может потребоваться перезапуск приложения.": "Allow Screen Recording for Doppiko in macOS Settings. A restart may be needed after granting access.",
            "Разрешите Doppiko управление компьютером в разделе «Универсальный доступ».": "Allow Doppiko in Accessibility in macOS Settings.",
            "Mac заблокирован. Разблокируйте его, чтобы Doppiko видел рабочий стол и выполнял действия. Разрешения менять не нужно.": "Unlock your Mac to use screen context and computer actions. Permissions do not need to change.",
            "Экран Mac спит. Разбудите его и повторите запрос.": "Wake the display and try again.",
            "Координаты действия выходят за пределы текущего снимка.": "The action is outside the current screen image.",
            "Управление остановлено.": "Computer control stopped.",
            "Приложение не найдено на этом Mac.": "The app was not found on this Mac.",
            "OpenAI не вернул ответ. Попробуйте короткий запрос.": "OpenAI returned no response. Try a shorter request.",
            "В записи не удалось разобрать речь. Проверьте выбранный микрофон и повторите фразу.": "No speech was recognized. Check the selected microphone and try again.",
            "Разрешите Doppiko доступ к экрану в настройках macOS.": "Allow screen access in macOS settings.",
            "Разрешите Doppiko «Универсальный доступ» в настройках macOS.": "Allow Accessibility access in macOS settings."
        ]
        if let translated = copy[value] { return translated }
        if value.hasPrefix("OpenAI временно ограничил") { return "OpenAI is temporarily limiting requests. Try again after the cooldown." }
        if value.hasPrefix("Ответ OpenAI достиг лимита длины") { return "The response reached its length limit. No actions were run. Try a shorter step." }
        return value
    }
}
