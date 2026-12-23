#pragma once

#include <string>
#include <vector>

// Which audio track a video should play, and when to ask the player for it.
namespace YTKACEAudioChoice {

enum Mode { Default = 0, Original = 1, Language = 2 };

struct Track {
    std::string identifier;  // "en.4": the language, then what kind of track it is
    bool autoDubbed;         // YouTube's own flag
};

inline bool endsWith(const std::string &text, const std::string &end) {
    return text.size() >= end.size() && text.compare(text.size() - end.size(), end.size(), end) == 0;
}

// YouTube marks the video's own audio with ".4" and its auto-dubs with ".10".
inline bool isOriginal(const Track &track) { return endsWith(track.identifier, ".4"); }
inline bool isAutoDub(const Track &track) { return track.autoDubbed || endsWith(track.identifier, ".10"); }

// "pt-BR.3" and "pt_br" to "pt-br"; old codes to the ones used now.
inline std::string languageTag(const std::string &text) {
    std::string tag = text.substr(0, text.find('.'));
    for (char &c : tag) {
        if (c == '_') c = '-';
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    }
    const size_t dash = tag.find('-');
    std::string base = tag.substr(0, dash);
    if (base == "iw") base = "he";
    if (base == "in") base = "id";
    if (base == "nb") base = "no";
    if (base == "tl") base = "fil";
    return dash == std::string::npos ? base : base + tag.substr(dash);
}

inline std::string baseLanguage(const std::string &tag) { return tag.substr(0, tag.find('-')); }

// The index of the track to play, or -1 to leave what plays. `playing` is -1 when unknown.
inline int choose(const std::vector<Track> &tracks, int playing, Mode mode, const std::string &language,
                  bool ignoreAutoDubs) {
    int original = -1;
    int best = -1;
    int bestScore = 0;
    const std::string wanted = languageTag(language);
    for (size_t i = 0; i < tracks.size(); i++) {
        if (original < 0 && isOriginal(tracks[i])) original = (int)i;
        const std::string tag = languageTag(tracks[i].identifier);
        if (wanted.empty() || baseLanguage(tag) != baseLanguage(wanted)) continue;
        const bool dub = isAutoDub(tracks[i]);
        if (dub && ignoreAutoDubs) continue;
        // The video's own audio, then a dub from the channel, then an automatic one; the exact region first.
        const int score = (isOriginal(tracks[i]) ? 6 : dub ? 2 : 4) + (tag == wanted ? 1 : 0);
        if (score > bestScore) {
            bestScore = score;
            best = (int)i;
        }
    }
    int target = -1;
    if (mode == Original) target = original;
    if (mode == Language) target = best;
    const bool playsAutoDub = playing >= 0 && isAutoDub(tracks[(size_t)playing]);
    if (target < 0 && ignoreAutoDubs && playsAutoDub) target = original;
    return target == playing ? -1 : target;
}

// The track to load a video with, before the player picks one. `expected` is the one YouTube would start.
inline int chooseStart(const std::vector<Track> &tracks, int expected, Mode mode, const std::string &language,
                       bool ignoreAutoDubs) {
    // Name the wanted track even if it is the expected one: YouTube can still start another.
    const int target = choose(tracks, -1, mode, language, ignoreAutoDubs);
    return target >= 0 ? target : choose(tracks, expected, mode, language, ignoreAutoDubs);
}

// What to do about a video that already plays. Asked again on every change until it plays the right track.
enum Step { Leave, Wait, Request };

struct Progress {
    static const int MaxRequests = 8;
    bool pickedByHand = false;
    int requests = 0;
};

// `target` comes from choose(). `accepted`: the player is already set to it. The player ignores a request
// made too early, and takes a moment to follow one it accepted.
inline Step nextStep(Progress &progress, bool playingKnown, int target, bool accepted) {
    if (progress.pickedByHand) return Leave;
    if (!playingKnown) return Wait;
    if (target < 0) return Leave;
    if (accepted && progress.requests > 0) return Wait;
    if (progress.requests >= Progress::MaxRequests) return Leave;
    progress.requests++;
    return Request;
}

}  // namespace YTKACEAudioChoice
