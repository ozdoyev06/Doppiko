#import <Foundation/Foundation.h>
#include <whisper/whisper.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

// A private, persistent keyword worker. It never opens a microphone, file of
// audio, network connection, shell or keychain. Each request is bounded JSONL.
static constexpr size_t maximumLine = 512 * 1024;
// A name prompt is a spelling hint, not acoustic evidence. Calibrate the
// likelihood floor against complete names, confusables and changing sounds in
// check-wake-worker.py; prompted names in noise/music must not activate.
static constexpr double minimumKeywordConfidence = 0.75;
static void emit(NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (!data) return;
    fwrite(data.bytes, 1, data.length, stdout); fputc('\n', stdout); fflush(stdout);
}
static void failure(NSString *code, NSString *identifier = nil) {
    emit(@{@"event": @"error", @"id": identifier ?: (id)NSNull.null, @"code": code});
}
static bool line(std::string &output) {
    output.clear(); bool overflow = false;
    for (;;) {
        int ch = getchar();
        if (ch == EOF) return !output.empty();
        if (ch == '\n') break;
        if (output.size() < maximumLine) output.push_back((char)ch); else overflow = true;
    }
    if (overflow) { output.clear(); failure(@"frame_too_large"); }
    return true;
}
struct TokenSpan { size_t begin, end; int64_t t0, t1; float probability; };
static bool wordCharacters(NSString *text) {
    return [text rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].location != NSNotFound;
}
static void discardLog(enum ggml_log_level, const char *, void *) {}
static bool stationaryEnvelope(const std::vector<float> &samples) {
    // Prompted ASR can confidently invent the name in steady broadband noise,
    // a held musical chord, silence or a DC offset. A spoken name contains
    // changing syllables. Compare only active 20 ms AC-energy blocks so quiet
    // padding and microphone gain cannot turn stationary noise into speech.
    constexpr size_t block = 320;
    std::vector<double> envelope;
    double peak = 0;
    for (size_t begin = 0; begin + block <= samples.size(); begin += block) {
        double mean = 0, squared = 0;
        for (size_t index = begin; index < begin + block; ++index) {
            mean += samples[index]; squared += samples[index] * samples[index];
        }
        mean /= block;
        double energy = std::sqrt(std::max(0.0, squared / block - mean * mean));
        envelope.push_back(energy); peak = std::max(peak, energy);
    }
    if (peak < 0.00001) return true;
    double sum = 0, squared = 0; size_t active = 0;
    for (double energy : envelope) {
        if (energy <= peak * 0.15) continue;
        ++active; sum += energy; squared += energy * energy;
    }
    if (active < 4) return true;
    double mean = sum / active;
    return std::sqrt(std::max(0.0, squared / active - mean * mean)) / mean < 0.10;
}
static bool stationaryTone(const std::vector<float> &samples) {
    // A stable single-frequency notification/test tone can make a language
    // model invent the prompted name. Speech has changing pitch/formants and
    // plosive gaps; reject only an unusually stable, repeated crossing period.
    int previous = -1, periods = 0;
    double sum = 0, squared = 0, energy = 0;
    for (size_t index = 0; index < samples.size(); ++index) {
        energy += samples[index] * samples[index];
        if (!index || samples[index] <= 0 || samples[index - 1] > 0) continue;
        if (previous >= 0) {
            double duration = (double)index - previous;
            if (duration >= 4 && duration <= 400) {
                ++periods; sum += duration; squared += duration * duration;
            }
        }
        previous = (int)index;
    }
    if (periods < 12 || energy / samples.size() < 0.00001) return false;
    const double mean = sum / periods;
    const double deviation = std::sqrt(std::max(0.0, squared / periods - mean * mean));
    return mean > 0 && deviation / mean < 0.025 && sum > samples.size() * 0.55;
}
static std::pair<size_t, size_t> speechBounds(const std::vector<float> &samples) {
    // Long quiet padding changes short-name token likelihoods and timestamps.
    // Retain generous phoneme margins; every returned offset is still mapped
    // into the original, untouched microphone window.
    constexpr size_t block = 320;
    std::vector<double> energies;
    double peak = 0;
    for (size_t begin = 0; begin + block <= samples.size(); begin += block) {
        double mean = 0, squared = 0;
        for (size_t index = begin; index < begin + block; ++index) {
            mean += samples[index]; squared += samples[index] * samples[index];
        }
        mean /= block;
        double energy = std::sqrt(std::max(0.0, squared / block - mean * mean));
        energies.push_back(energy); peak = std::max(peak, energy);
    }
    size_t first = energies.size(), last = 0;
    for (size_t index = 0; index < energies.size(); ++index) {
        if (energies[index] <= peak * 0.08) continue;
        first = std::min(first, index); last = index;
    }
    if (first == energies.size()) return {0, samples.size()};
    const size_t begin = first * block > 3200 ? first * block - 3200 : 0;
    return {begin, std::min(samples.size(), (last + 1) * block + 4000)};
}

int main(int argc, char **argv) {
    @autoreleasepool {
        std::string model, language = "ru";
        int audioContext = 192; bool diagnosticText = false, usePrompt = true;
        for (int index = 1; index < argc; ++index) {
            if (!strcmp(argv[index], "--model") && index + 1 < argc) model = argv[++index];
            else if (!strcmp(argv[index], "--language") && index + 1 < argc) language = argv[++index];
            else if (!strcmp(argv[index], "--audio-context") && index + 1 < argc) audioContext = atoi(argv[++index]);
            else if (!strcmp(argv[index], "--diagnostic-text")) diagnosticText = true;
            else if (!strcmp(argv[index], "--no-prompt")) usePrompt = false;
            else { failure(@"invalid_arguments"); return 64; }
        }
        if (model.empty() || (language != "ru" && language != "en") || audioContext < 150 || audioContext > 1500) {
            failure(@"invalid_arguments"); return 64;
        }
        whisper_log_set(discardLog, nullptr);
        const auto loadingStarted = std::chrono::steady_clock::now();
        if (diagnosticText) { fprintf(stderr, "LOCAL_WAKE_STAGE model_load_start\n"); fflush(stderr); }
        auto contextParameters = whisper_context_default_params();
        contextParameters.use_gpu = false;
        contextParameters.flash_attn = false;
        auto *context = whisper_init_from_file_with_params(model.c_str(), contextParameters);
        if (!context) { failure(@"model_load_failed"); return 65; }
        if (diagnosticText) {
            fprintf(stderr, "LOCAL_WAKE_STAGE model_load_ready %.3f\n", std::chrono::duration<double>(std::chrono::steady_clock::now() - loadingStarted).count());
            fflush(stderr);
        }
        NSRegularExpression *name = [NSRegularExpression regularExpressionWithPattern:
            @"(?<![\\p{L}\\p{N}_])(?:doppiko|dopiko|доппико|допико)(?![\\p{L}\\p{N}_])"
            options:NSRegularExpressionCaseInsensitive error:nil];
        NSRegularExpression *words = [NSRegularExpression regularExpressionWithPattern:@"[\\p{L}\\p{N}]+"
            options:0 error:nil];
        emit(@{@"event": @"ready", @"sampleRate": @16000, @"version": @"1.8.3", @"networkUsed": @NO});
        std::string request;
        while (line(request)) {
            @autoreleasepool {
                if (request.empty()) continue;
                NSData *json = [NSData dataWithBytes:request.data() length:request.size()];
                id decoded = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
                if (![decoded isKindOfClass:NSDictionary.class]) { failure(@"invalid_frame"); continue; }
                NSDictionary *frame = decoded;
                NSString *identifier = [frame[@"id"] isKindOfClass:NSString.class] ? frame[@"id"] : nil;
                NSNumber *rateValue = [frame[@"sampleRate"] isKindOfClass:NSNumber.class] ? frame[@"sampleRate"] : nil;
                NSNumber *firstValue = [frame[@"firstSample"] isKindOfClass:NSNumber.class] ? frame[@"firstSample"] : nil;
                NSString *base64 = [frame[@"pcm16"] isKindOfClass:NSString.class] ? frame[@"pcm16"] : nil;
                int rate = rateValue.intValue; int64_t first = firstValue.longLongValue;
                if (!identifier.length || identifier.length > 128 || !rateValue || !firstValue || first < 0 ||
                    first > INT64_MAX - 1000000 || (rate != 16000 && rate != 24000) || !base64) {
                    failure(@"invalid_frame", identifier); continue;
                }
                NSData *pcm = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
                size_t count = pcm.length / 2;
                if (!pcm || pcm.length % 2 || count < (size_t)rate / 4 || count > (size_t)rate * 3) {
                    failure(@"invalid_pcm_length", identifier); continue;
                }
                const auto *bytes = (const uint8_t *)pcm.bytes;
                size_t outputCount = count * 16000 / rate;
                std::vector<float> samples(outputCount);
                auto source = [&](size_t index) {
                    index = std::min(index, count - 1);
                    int16_t value = (int16_t)((uint16_t)bytes[index * 2] | (uint16_t)bytes[index * 2 + 1] << 8);
                    return (float)value / 32768.0f;
                };
                for (size_t index = 0; index < outputCount; ++index) {
                    double position = (double)index * rate / 16000;
                    size_t lower = (size_t)position; float mix = (float)(position - lower);
                    samples[index] = source(lower) * (1 - mix) + source(lower + 1) * mix;
                }
                if (stationaryEnvelope(samples) || stationaryTone(samples)) {
                    emit(@{@"event": @"result", @"id": identifier, @"recognized": @NO, @"keyword": @"",
                        @"keywordStartSample": NSNull.null, @"keywordEndSample": NSNull.null, @"confidence": @0, @"computeMs": @0,
                        @"hasCommandWords": @NO, @"commandEndSample": NSNull.null,
                        @"hasWords": @NO, @"speechEndSample": NSNull.null,
                        @"lastWordStartSample": NSNull.null, @"sampleRate": @(rate),
                        @"acousticRejected": @YES});
                    continue;
                }
                // The same short name at low microphone gain must keep its
                // consonants above the log-mel floor. Apply bounded gain only
                // after acoustic rejection, without changing normal speech.
                float peak = 0;
                for (float sample : samples) peak = std::max(peak, std::abs(sample));
                if (peak > 0.00001f && peak < 0.2f) {
                    const float gain = std::min(12.0f, 0.5f / peak);
                    for (float &sample : samples) sample *= gain;
                }
                auto bounds = speechBounds(samples);
                // Normalize padding only around isolated short utterances.
                // Keep longer phrases intact: cropping them can change the
                // decoder's separation of a name from ordinary nearby words.
                if (bounds.second - bounds.first > 24000) bounds = {0, samples.size()};
                const int64_t inferredFirst = first + (int64_t)bounds.first * rate / 16000;
                const int64_t inferredCount = (int64_t)(bounds.second - bounds.first) * rate / 16000;
                auto sampleAt = [&](int64_t centiseconds) {
                    return inferredFirst + std::min(inferredCount, std::max<int64_t>(0, centiseconds * rate / 100));
                };
                auto parameters = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
                parameters.n_threads = 2; parameters.max_tokens = 24; parameters.no_context = true;
                parameters.temperature = 0; parameters.temperature_inc = 0; parameters.greedy.best_of = 1;
                parameters.language = language.c_str(); parameters.detect_language = false;
                parameters.initial_prompt = usePrompt ? (language == "ru" ? "Доппико." : "Doppiko.") : nullptr;
                parameters.single_segment = true; parameters.no_timestamps = false; parameters.token_timestamps = true;
                parameters.audio_ctx = audioContext;
                parameters.print_special = false; parameters.print_progress = false;
                parameters.print_realtime = false; parameters.print_timestamps = false;
                const auto started = std::chrono::steady_clock::now();
                if (whisper_full(context, parameters, samples.data() + bounds.first, (int)(bounds.second - bounds.first)) != 0) {
                    failure(@"decode_failed", identifier); continue;
                }
                double milliseconds = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();
                std::string textBytes; std::vector<TokenSpan> spans;
                float noSpeech = 1;
                for (int segment = 0; segment < whisper_full_n_segments(context); ++segment) {
                    noSpeech = std::min(noSpeech, whisper_full_get_segment_no_speech_prob(context, segment));
                    for (int token = 0; token < whisper_full_n_tokens(context, segment); ++token) {
                        auto data = whisper_full_get_token_data(context, segment, token);
                        if (data.id >= whisper_token_eot(context)) continue;
                        const char *part = whisper_full_get_token_text(context, segment, token);
                        if (!part) continue;
                        size_t begin = textBytes.size(); textBytes += part;
                        spans.push_back({begin, textBytes.size(), data.t0, data.t1, data.p});
                    }
                }
                // A token limit can end in the middle of a UTF-8 scalar.
                // Preserve the valid prefix (including an earlier keyword),
                // rather than discarding an otherwise complete utterance.
                NSString *text = nil;
                for (size_t trim = 0; trim <= 3 && trim <= textBytes.size() && !text; ++trim) {
                    text = [[NSString alloc] initWithBytes:textBytes.data() length:textBytes.size() - trim encoding:NSUTF8StringEncoding];
                }
                if (!text) text = @"";
                NSTextCheckingResult *match = [name firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
                double confidence = 0; int matching = 0;
                int64_t keywordStart = INT64_MAX, keywordEnd = -1, speechEnd = -1, commandEnd = -1;
                NSRange byteMatch = NSMakeRange(NSNotFound, 0);
                if (match) {
                    byteMatch.location = [[text substringToIndex:match.range.location] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                    byteMatch.length = [[text substringWithRange:match.range] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                }
                for (const auto &span : spans) {
                    if (span.t1 < 0) continue;
                    int64_t end = sampleAt(span.t1);
                    speechEnd = std::max(speechEnd, end);
                    if (match && span.begin < byteMatch.location + byteMatch.length && span.end > byteMatch.location) {
                        confidence += span.probability; ++matching; keywordEnd = std::max(keywordEnd, end);
                        if (span.t0 >= 0) keywordStart = std::min(keywordStart, sampleAt(span.t0));
                    } else if (match && span.begin >= byteMatch.location + byteMatch.length) commandEnd = std::max(commandEnd, end);
                }
                if (matching) confidence /= matching;
                // Keep the onset of the final complete lexical word outside
                // the name. A window may repeat an earlier wake word; its
                // trailing token/end timestamp alone is not a new command.
                int64_t lastWordStart = -1;
                for (NSTextCheckingResult *word in [words matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
                    if ([name firstMatchInString:text options:0 range:word.range]) continue;
                    size_t begin = [[text substringToIndex:word.range.location] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                    size_t end = begin + [[text substringWithRange:word.range] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                    int64_t onset = INT64_MAX;
                    for (const auto &span : spans) {
                        if (span.t0 >= 0 && span.begin < end && span.end > begin)
                            onset = std::min(onset, sampleAt(span.t0));
                    }
                    if (onset != INT64_MAX) lastWordStart = onset;
                }
                NSString *withoutNames = [name stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
                NSString *tail = match ? [text substringFromIndex:NSMaxRange(match.range)] : @"";
                tail = [name stringByReplacingMatchesInString:tail options:0 range:NSMakeRange(0, tail.length) withTemplate:@""];
                bool speechEvidence = speechEnd > first && noSpeech <= 0.65;
                bool recognized = match && keywordEnd > first && confidence >= minimumKeywordConfidence && speechEvidence;
                bool commandWords = recognized && wordCharacters(tail) && commandEnd > keywordEnd;
                NSMutableDictionary *result = [@{@"event": @"result", @"id": identifier,
                    @"recognized": @(recognized), @"keyword": recognized ? @"Доппико" : @"",
                    @"keywordStartSample": recognized && keywordStart < keywordEnd ? @(keywordStart) : (id)NSNull.null,
                    @"keywordEndSample": recognized ? @(keywordEnd) : (id)NSNull.null,
                    @"confidence": @(std::isfinite(confidence) ? confidence : 0), @"computeMs": @(milliseconds),
                    @"hasCommandWords": @(commandWords),
                    @"commandEndSample": commandWords ? @(commandEnd) : (id)NSNull.null,
                    @"hasWords": @(speechEvidence && wordCharacters(withoutNames)),
                    @"speechEndSample": speechEnd >= 0 ? @(speechEnd) : (id)NSNull.null,
                    @"lastWordStartSample": speechEvidence && wordCharacters(withoutNames) && lastWordStart >= first && lastWordStart < speechEnd ? @(lastWordStart) : (id)NSNull.null,
                    @"sampleRate": @(rate)} mutableCopy];
                if (diagnosticText) {
                    result[@"diagnosticText"] = text; // Explicit synthetic-fixture-only CLI flag.
                    result[@"noSpeechProbability"] = @(noSpeech);
                }
                emit(result);
            }
        }
        whisper_free(context);
        return 0;
    }
}
