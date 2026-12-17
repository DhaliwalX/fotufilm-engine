#include "film/assets/json_value.hpp"

#include <clocale>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#if defined(__APPLE__)
#include <xlocale.h>
#endif

namespace film::assets {

double parseDoubleCLocale(const char* s, char** end) noexcept {
#if defined(__APPLE__)
    return strtod_l(s, end, nullptr); // A null locale selects the C locale on Darwin.
#else
    // Portable path (Emscripten, Linux): strtod follows the global numeric locale, so present it
    // the text with that locale's decimal point. Only the C and "." locales take the fast path.
    const char* dp = std::localeconv() ? std::localeconv()->decimal_point : nullptr;
    if (!dp || (dp[0] == '.' && dp[1] == '\0')) return std::strtod(s, end);
    const size_t dpLen = std::strlen(dp);
    char buf[512];
    size_t o = 0;
    const char* dot = nullptr;
    for (const char* p = s; *p && o + dpLen + 1 < sizeof(buf); ++p) {
        if (*p == '.' && !dot) {
            dot = p;
            std::memcpy(buf + o, dp, dpLen);
            o += dpLen;
        } else {
            buf[o++] = *p;
        }
    }
    buf[o] = '\0';
    char* bufEnd = nullptr;
    const double v = std::strtod(buf, &bufEnd);
    if (end) {
        size_t consumed = static_cast<size_t>(bufEnd - buf);
        if (dot && consumed > static_cast<size_t>(dot - s)) consumed -= dpLen - 1; // map back past the point
        *end = const_cast<char*>(s) + consumed;
    }
    return v;
#endif
}

namespace {

void appendUtf8(std::string& out, uint32_t cp) {
    if (cp < 0x80u) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800u) {
        out.push_back(static_cast<char>(0xC0u | (cp >> 6)));
        out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
    } else if (cp < 0x10000u) {
        out.push_back(static_cast<char>(0xE0u | (cp >> 12)));
        out.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
        out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
    } else {
        out.push_back(static_cast<char>(0xF0u | (cp >> 18)));
        out.push_back(static_cast<char>(0x80u | ((cp >> 12) & 0x3Fu)));
        out.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
        out.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
    }
}

} // namespace

class JsonParser {
public:
    JsonParser(std::string_view text, std::string& error) : text_(text), error_(error) {}

    bool parseDocument(JsonValue& out) {
        skipWhitespace();
        if (!parseValue(out, 0)) return false;
        skipWhitespace();
        if (pos_ != text_.size()) return fail("unexpected content after the JSON document");
        return true;
    }

private:
    bool fail(const char* what) {
        error_ = std::string("JSON syntax error at byte ") + std::to_string(pos_) + ": " + what;
        return false;
    }

    void skipWhitespace() noexcept {
        while (pos_ < text_.size()) {
            const char c = text_[pos_];
            if (c != ' ' && c != '\t' && c != '\n' && c != '\r') break;
            ++pos_;
        }
    }

    bool consumeLiteral(std::string_view lit) noexcept {
        if (text_.substr(pos_, lit.size()) != lit) return false;
        pos_ += lit.size();
        return true;
    }

    bool parseValue(JsonValue& out, int depth) {
        if (depth > JsonValue::kMaxDepth) return fail("document is nested too deeply");
        if (++values_ > JsonValue::kMaxValues) return fail("document holds too many values");
        if (pos_ >= text_.size()) return fail("unexpected end of document");
        const char c = text_[pos_];
        switch (c) {
            case '{': return parseObject(out, depth);
            case '[': return parseArray(out, depth);
            case '"':
                out.kind_ = JsonValue::Kind::String;
                return parseString(out.string_);
            case 't':
                if (!consumeLiteral("true")) return fail("invalid literal");
                out.kind_ = JsonValue::Kind::Bool;
                out.bool_ = true;
                return true;
            case 'f':
                if (!consumeLiteral("false")) return fail("invalid literal");
                out.kind_ = JsonValue::Kind::Bool;
                out.bool_ = false;
                return true;
            case 'n':
                if (!consumeLiteral("null")) return fail("invalid literal");
                out.kind_ = JsonValue::Kind::Null;
                return true;
            default:
                if (c == '-' || (c >= '0' && c <= '9')) return parseNumber(out);
                return fail("unexpected character");
        }
    }

    bool parseObject(JsonValue& out, int depth) {
        out.kind_ = JsonValue::Kind::Object;
        ++pos_; // '{'
        skipWhitespace();
        if (pos_ < text_.size() && text_[pos_] == '}') { ++pos_; return true; }
        while (true) {
            skipWhitespace();
            if (pos_ >= text_.size() || text_[pos_] != '"') return fail("expected a string object key");
            std::string key;
            if (!parseString(key)) return false;
            skipWhitespace();
            if (pos_ >= text_.size() || text_[pos_] != ':') return fail("expected ':' after object key");
            ++pos_;
            skipWhitespace();
            JsonValue member;
            if (!parseValue(member, depth + 1)) return false;
            out.members_.emplace_back(std::move(key), std::move(member));
            skipWhitespace();
            if (pos_ >= text_.size()) return fail("unterminated object");
            if (text_[pos_] == ',') { ++pos_; continue; }
            if (text_[pos_] == '}') { ++pos_; return true; }
            return fail("expected ',' or '}' in object");
        }
    }

    bool parseArray(JsonValue& out, int depth) {
        out.kind_ = JsonValue::Kind::Array;
        ++pos_; // '['
        skipWhitespace();
        if (pos_ < text_.size() && text_[pos_] == ']') { ++pos_; return true; }
        while (true) {
            skipWhitespace();
            JsonValue element;
            if (!parseValue(element, depth + 1)) return false;
            out.array_.push_back(std::move(element));
            skipWhitespace();
            if (pos_ >= text_.size()) return fail("unterminated array");
            if (text_[pos_] == ',') { ++pos_; continue; }
            if (text_[pos_] == ']') { ++pos_; return true; }
            return fail("expected ',' or ']' in array");
        }
    }

    bool parseHex4(uint32_t& out) {
        if (pos_ + 4 > text_.size()) return fail("truncated \\u escape");
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) {
            const char h = text_[pos_ + static_cast<size_t>(i)];
            v <<= 4;
            if (h >= '0' && h <= '9') v |= static_cast<uint32_t>(h - '0');
            else if (h >= 'a' && h <= 'f') v |= static_cast<uint32_t>(h - 'a' + 10);
            else if (h >= 'A' && h <= 'F') v |= static_cast<uint32_t>(h - 'A' + 10);
            else return fail("invalid \\u escape");
        }
        pos_ += 4;
        out = v;
        return true;
    }

    bool parseString(std::string& out) {
        ++pos_; // opening quote
        while (true) {
            if (pos_ >= text_.size()) return fail("unterminated string");
            const unsigned char c = static_cast<unsigned char>(text_[pos_]);
            if (c == '"') { ++pos_; return true; }
            if (c < 0x20u) return fail("unescaped control character in string");
            if (c != '\\') { out.push_back(static_cast<char>(c)); ++pos_; continue; }
            ++pos_;
            if (pos_ >= text_.size()) return fail("unterminated escape");
            const char e = text_[pos_++];
            switch (e) {
                case '"':  out.push_back('"');  break;
                case '\\': out.push_back('\\'); break;
                case '/':  out.push_back('/');  break;
                case 'b':  out.push_back('\b'); break;
                case 'f':  out.push_back('\f'); break;
                case 'n':  out.push_back('\n'); break;
                case 'r':  out.push_back('\r'); break;
                case 't':  out.push_back('\t'); break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!parseHex4(cp)) return false;
                    if (cp >= 0xD800u && cp <= 0xDBFFu) {
                        if (pos_ + 2 > text_.size() || text_[pos_] != '\\' || text_[pos_ + 1] != 'u') {
                            return fail("unpaired UTF-16 surrogate");
                        }
                        pos_ += 2;
                        uint32_t lo = 0;
                        if (!parseHex4(lo)) return false;
                        if (lo < 0xDC00u || lo > 0xDFFFu) return fail("unpaired UTF-16 surrogate");
                        cp = 0x10000u + ((cp - 0xD800u) << 10) + (lo - 0xDC00u);
                    } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
                        return fail("unpaired UTF-16 surrogate");
                    }
                    appendUtf8(out, cp);
                    break;
                }
                default:
                    return fail("invalid escape sequence");
            }
        }
    }

    bool parseNumber(JsonValue& out) {
        const size_t start = pos_;
        auto isDigit = [&](size_t p) noexcept { return p < text_.size() && text_[p] >= '0' && text_[p] <= '9'; };
        if (text_[pos_] == '-') ++pos_;
        if (!isDigit(pos_)) return fail("invalid number");
        if (text_[pos_] == '0') {
            ++pos_;
        } else {
            while (isDigit(pos_)) ++pos_;
        }
        if (pos_ < text_.size() && text_[pos_] == '.') {
            ++pos_;
            if (!isDigit(pos_)) return fail("invalid number");
            while (isDigit(pos_)) ++pos_;
        }
        if (pos_ < text_.size() && (text_[pos_] == 'e' || text_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < text_.size() && (text_[pos_] == '+' || text_[pos_] == '-')) ++pos_;
            if (!isDigit(pos_)) return fail("invalid number");
            while (isDigit(pos_)) ++pos_;
        }
        const std::string token(text_.substr(start, pos_ - start));
        char* end = nullptr;
        const double v = parseDoubleCLocale(token.c_str(), &end);
        if (end != token.c_str() + token.size()) { pos_ = start; return fail("invalid number"); }
        if (!std::isfinite(v)) { pos_ = start; return fail("number is outside the representable range"); }
        out.kind_   = JsonValue::Kind::Number;
        out.number_ = v;
        return true;
    }

    std::string_view text_;
    std::string&     error_;
    size_t           pos_ = 0;
    size_t           values_ = 0;
};

const JsonValue* JsonValue::find(std::string_view key) const noexcept {
    if (kind_ != Kind::Object) return nullptr;
    for (auto it = members_.rbegin(); it != members_.rend(); ++it) {
        if (it->first == key) return &it->second;
    }
    return nullptr;
}

bool JsonValue::parse(std::string_view text, JsonValue& out, std::string& error) {
    out = JsonValue{};
    error.clear();
    // Tolerate a UTF-8 byte-order mark, which some editors prepend.
    if (text.size() >= 3 && static_cast<unsigned char>(text[0]) == 0xEFu &&
        static_cast<unsigned char>(text[1]) == 0xBBu && static_cast<unsigned char>(text[2]) == 0xBFu) {
        text.remove_prefix(3);
    }
    JsonParser parser(text, error);
    if (!parser.parseDocument(out)) {
        out = JsonValue{};
        return false;
    }
    return true;
}

} // namespace film::assets
