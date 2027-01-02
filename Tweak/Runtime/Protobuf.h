// Reads and writes protobuf messages without knowing their schema, for changing
// YouTube's responses before they are parsed.
#pragma once

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

struct PBField {
    uint64_t number;
    int type;
    uint64_t value;
    std::string bytes;
};

inline bool PBReadVarint(const std::string &data, size_t &index, uint64_t &out) {
    out = 0;
    for (int shift = 0; shift < 64; shift += 7) {
        if (index >= data.size()) return false;
        const uint8_t byte = (uint8_t)data[index++];
        out |= (uint64_t)(byte & 0x7f) << shift;
        if (byte < 0x80) return true;
    }
    return false;
}

inline void PBWriteVarint(std::string &out, uint64_t value) {
    while (value >= 0x80) {
        out.push_back((char)((value & 0x7f) | 0x80));
        value >>= 7;
    }
    out.push_back((char)value);
}

inline bool PBParse(const std::string &data, std::vector<PBField> &fields) {
    size_t index = 0;
    while (index < data.size()) {
        uint64_t key = 0;
        if (!PBReadVarint(data, index, key)) return false;
        PBField field;
        field.number = key >> 3;
        field.type = (int)(key & 7);
        field.value = 0;
        if (field.number == 0) return false;
        switch (field.type) {
            case 0:
                if (!PBReadVarint(data, index, field.value)) return false;
                break;
            case 1:
                if (index + 8 > data.size()) return false;
                field.bytes = data.substr(index, 8);
                index += 8;
                break;
            case 5:
                if (index + 4 > data.size()) return false;
                field.bytes = data.substr(index, 4);
                index += 4;
                break;
            case 2: {
                uint64_t length = 0;
                if (!PBReadVarint(data, index, length) || length > data.size() - index) return false;
                field.bytes = data.substr(index, (size_t)length);
                index += (size_t)length;
                break;
            }
            default:
                return false;
        }
        fields.push_back(std::move(field));
    }
    return true;
}

inline std::string PBSerialize(const std::vector<PBField> &fields) {
    std::string out;
    for (const PBField &field : fields) {
        PBWriteVarint(out, (field.number << 3) | (uint64_t)field.type);
        if (field.type == 0) {
            PBWriteVarint(out, field.value);
        } else if (field.type == 2) {
            PBWriteVarint(out, field.bytes.size());
            out += field.bytes;
        } else {
            out += field.bytes;
        }
    }
    return out;
}

inline PBField PBMessage(uint64_t number, const std::string &bytes) {
    PBField field;
    field.number = number;
    field.type = 2;
    field.value = 0;
    field.bytes = bytes;
    return field;
}

inline bool PBContains(const std::string &data, const char *needle) {
    return data.find(needle) != std::string::npos;
}
