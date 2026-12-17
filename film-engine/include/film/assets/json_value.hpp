#pragma once
// Minimal strict JSON (RFC 8259) document reader for run-time stock definitions.
// Self-contained (no third-party code): a recursive-descent parser into an owning value tree,
// bounded in nesting depth, with locale-independent correctly-rounded number conversion.

#include <cstddef>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace film::assets {

// strtod for '.'-decimal text whatever numeric locale the host application has selected.
double parseDoubleCLocale(const char* s, char** end) noexcept;

class JsonValue {
public:
    enum class Kind : unsigned char { Null, Bool, Number, String, Array, Object };

    using Member = std::pair<std::string, JsonValue>;

    JsonValue() = default;

    Kind kind() const noexcept { return kind_; }
    bool isNull() const noexcept { return kind_ == Kind::Null; }
    bool isBool() const noexcept { return kind_ == Kind::Bool; }
    bool isNumber() const noexcept { return kind_ == Kind::Number; }
    bool isString() const noexcept { return kind_ == Kind::String; }
    bool isArray() const noexcept { return kind_ == Kind::Array; }
    bool isObject() const noexcept { return kind_ == Kind::Object; }

    bool boolean() const noexcept { return bool_; }
    double number() const noexcept { return number_; }
    const std::string& string() const noexcept { return string_; }
    const std::vector<JsonValue>& array() const noexcept { return array_; }
    const std::vector<Member>& members() const noexcept { return members_; }

    // Object member lookup; a repeated key resolves to its last occurrence. Returns nullptr when
    // this value is not an object or the key is absent.
    const JsonValue* find(std::string_view key) const noexcept;

    // Parses one complete JSON document (surrounding whitespace allowed, nothing else after it).
    // On failure returns false and writes a message naming the byte offset into `error`.
    static bool parse(std::string_view text, JsonValue& out, std::string& error);

    static constexpr int    kMaxDepth  = 64;
    // Upper bound on the number of values (of any kind) in one document. Each parsed value costs
    // about 90 bytes, so this caps the tree at a few tens of megabytes whatever the input holds.
    static constexpr size_t kMaxValues = 500000;

private:
    friend class JsonParser;

    Kind                   kind_   = Kind::Null;
    bool                   bool_   = false;
    double                 number_ = 0.0;
    std::string            string_;
    std::vector<JsonValue> array_;
    std::vector<Member>    members_;
};

} // namespace film::assets
