// YouTube's mobile site answers a channel search with the list rows the app
// can draw, but inside the whole channel page and with the site's own paging.
// This turns its response into one the app understands.
#pragma once

#include "../../Runtime/Protobuf.h"

namespace YTKACEChannelSearch {

// Field numbers in the response.
const uint64_t Context = 1;
const uint64_t Contents = 9;
const uint64_t ContinuationContents = 10;
const uint64_t ReceivedActions = 30;
const uint64_t AppendItems = 160980450;    // appendContinuationItemsAction
const uint64_t ContinuationItem = 159495980;
const uint64_t ContinuationCommand = 280298060;
const uint64_t SingleColumn = 58173949;
const uint64_t Tab = 58174010;
const uint64_t SectionList = 49399797;
const uint64_t ItemSection = 50195462;
const uint64_t SearchBox = 65526376;
const uint64_t Message = 58508690;
const uint64_t Video = 50630979;
const uint64_t Playlist = 50742631;
const uint64_t VideoBadge = 13;
const uint64_t Badge = 128361622;         // metadataBadgeRenderer
const uint64_t NextContinuation = 52047593;

inline PBField Number(uint64_t number, uint64_t value) {
    PBField field;
    field.number = number;
    field.type = 0;
    field.value = value;
    return field;
}

// The first submessage with this number, or an empty string.
inline std::string Child(const std::string &message, uint64_t number) {
    std::vector<PBField> fields;
    if (!PBParse(message, fields)) return std::string();
    for (PBField &field : fields) {
        if (field.number == number && field.type == 2) return std::move(field.bytes);
    }
    return std::string();
}

inline std::string Wrap(uint64_t number, const std::string &bytes) {
    return PBSerialize({PBMessage(number, bytes)});
}

// Drops what doesn't work in the app. The ⋯ menus are for a signed-out
// visitor: every item opens a sign-in page. The captions badge (plain style,
// unlike "Free with ads") takes the place of a video's views and date.
inline std::string Cleaned(const std::string &row) {
    std::vector<PBField> fields;
    if (!PBParse(row, fields) || fields.size() != 1) return row;
    const bool video = fields[0].number == Video;
    const uint64_t menu = video ? 25 : fields[0].number == Playlist ? 18 : 0;
    std::vector<PBField> parts;
    if (menu == 0 || !PBParse(fields[0].bytes, parts)) return row;
    std::vector<PBField> kept;
    for (PBField &part : parts) {
        if (part.number == menu) continue;
        if (video && part.number == VideoBadge && part.type == 2) {
            std::vector<PBField> badge;
            bool plain = false;
            if (PBParse(Child(part.bytes, Badge), badge)) {
                for (const PBField &field : badge) plain |= field.number == 2 && field.type == 0 && field.value == 1;
            }
            if (plain) continue;
        }
        kept.push_back(std::move(part));
    }
    return Wrap(fields[0].number, PBSerialize(kept));
}

// Collects the rows from a list of sections, and the token for the next page.
inline void Collect(const std::string &list, uint64_t sectionField,
                    std::vector<PBField> &rows, std::string &token) {
    std::vector<PBField> sections;
    if (!PBParse(list, sections)) return;
    for (const PBField &section : sections) {
        if (section.number != sectionField || section.type != 2) continue;
        const std::string next = Child(section.bytes, ContinuationItem);
        if (!next.empty()) {
            token = Child(Child(Child(next, 2), ContinuationCommand), 1);
            continue;
        }
        std::vector<PBField> items;
        if (!PBParse(Child(section.bytes, ItemSection), items)) continue;
        for (const PBField &item : items) {
            if (item.number != 1 || item.type != 2 || !Child(item.bytes, SearchBox).empty()) continue;
            rows.push_back(PBMessage(1, Cleaned(item.bytes)));
        }
    }
}

// The app's section list: one section with every row, then the next page.
inline std::string List(const std::vector<PBField> &rows, const std::string &token) {
    std::vector<PBField> list;
    if (!rows.empty()) list.push_back(PBMessage(1, Wrap(ItemSection, PBSerialize(rows))));
    if (!token.empty()) list.push_back(PBMessage(2, Wrap(NextContinuation, Wrap(1, token))));
    return PBSerialize(list);
}

// Rewrites a response from the site. YouTube repeats the version a request was
// sent with in the response's context, which tells these apart from the app's
// own. unavailable is shown for channels the site has no search for, like
// YouTube's own topic channels. Returns false, leaving the response alone,
// when it isn't from the site or isn't shaped as expected.
inline bool Rewrite(std::string &response, const std::string &version, const std::string &unavailable) {
    std::vector<PBField> fields;
    if (Child(response, Context).find(version) == std::string::npos || !PBParse(response, fields)) return false;
    std::vector<PBField> rows;
    std::string token;
    for (const PBField &field : fields) {
        if (field.number != ReceivedActions || field.type != 2) continue;
        const std::string items = Child(field.bytes, AppendItems);
        if (items.empty()) continue;
        Collect(items, 2, rows, token);
        response = Wrap(ContinuationContents, Wrap(SectionList, List(rows, token)));
        return true;
    }
    std::vector<PBField> tabs;
    if (!PBParse(Child(Child(response, Contents), SingleColumn), tabs) || tabs.empty()) return false;
    bool found = false;
    for (const PBField &entry : tabs) {
        if (entry.number != 1 || entry.type != 2) continue;
        const std::string list = Child(Child(Child(entry.bytes, Tab), 4), SectionList);
        // Only the search tab has the search box.
        std::vector<PBField> sections;
        if (!PBParse(list, sections)) continue;
        for (const PBField &section : sections) {
            if (section.number == 1 && section.type == 2 &&
                !Child(Child(Child(section.bytes, ItemSection), 1), SearchBox).empty()) found = true;
        }
        if (!found) continue;
        Collect(list, 1, rows, token);
        break;
    }
    if (!found) {
        const std::string text = Wrap(1, Wrap(1, unavailable));
        rows.push_back(PBMessage(1, Wrap(Message, Wrap(1, text))));
    }
    const std::string tab = PBSerialize({
        Number(3, 1),                                       // selected
        PBMessage(4, Wrap(SectionList, List(rows, token))),
    });
    const std::string column = PBSerialize({
        PBMessage(1, Wrap(Tab, tab)),
        Number(2, 1),                                       // hide the tab bar
        Number(3, 1),                                       // no swiping between tabs
    });
    response = Wrap(Contents, Wrap(SingleColumn, column));
    return true;
}

}  // namespace YTKACEChannelSearch
