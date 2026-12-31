#include "model/json.h"
#include "platform/file_utils.h"
#include <cmath>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {
constexpr size_t kJsonMaxStringBytes = 4096;
constexpr size_t kJsonMaxKeyBytes = 512;
constexpr size_t kJsonMaxContainerItems = 2048;
constexpr size_t kJsonMaxNodes = 32768;
constexpr int kJsonMaxDepth = 32;
constexpr size_t kJsonMaxNumberChars = 128;

void JSkipWs(std::string const& s, size_t& i) {
    while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) i++;
}

bool JParseHex4(std::string const& s, size_t& i, unsigned& out) {
    if (i + 4 > s.size()) return false;
    unsigned cp = 0;
    for (int k = 0; k < 4; k++) {
        char h = s[i + k];
        cp <<= 4;
        if (h >= '0' && h <= '9') cp |= (unsigned)(h - '0');
        else if (h >= 'a' && h <= 'f') cp |= (unsigned)(h - 'a' + 10);
        else if (h >= 'A' && h <= 'F') cp |= (unsigned)(h - 'A' + 10);
        else return false;
    }
    i += 4;
    out = cp;
    return true;
}

bool JParseString(std::string const& s, size_t& i, std::string& out) {
    if (i >= s.size() || s[i] != '"') return false;
    i++;
    out.clear();
    while (i < s.size()) {
        char c = s[i++];
        if (c == '"') return out.size() <= kJsonMaxStringBytes && IsValidUtf8(out);
        if ((unsigned char)c < 0x20) return false;
        if (c == '\\') {
            if (i >= s.size()) return false;
            char e = s[i++];
            switch (e) {
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    unsigned cp = 0;
                    if (!JParseHex4(s, i, cp)) return false;
                    if (cp >= 0xD800 && cp <= 0xDBFF) {
                        // High surrogate: must be followed by a low surrogate escape.
                        if (i + 2 > s.size() || s[i] != '\\' || s[i + 1] != 'u') return false;
                        i += 2;
                        unsigned lo = 0;
                        if (!JParseHex4(s, i, lo)) return false;
                        if (lo < 0xDC00 || lo > 0xDFFF) return false;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                        return false; // lone low surrogate
                    }
                    if (cp < 0x80) out.push_back((char)cp);
                    else if (cp < 0x800) {
                        out.push_back((char)(0xC0 | (cp >> 6)));
                        out.push_back((char)(0x80 | (cp & 0x3F)));
                    } else if (cp < 0x10000) {
                        out.push_back((char)(0xE0 | (cp >> 12)));
                        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
                        out.push_back((char)(0x80 | (cp & 0x3F)));
                    } else {
                        out.push_back((char)(0xF0 | (cp >> 18)));
                        out.push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
                        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
                        out.push_back((char)(0x80 | (cp & 0x3F)));
                    }
                    break;
                }
                default: return false;
            }
        } else {
            out.push_back(c);
        }
        if (out.size() > kJsonMaxStringBytes) return false;
    }
    return false;
}

// Strict RFC 8259 number grammar:
//   number = [ '-' ] ( '0' | digit1-9 *DIGIT ) [ '.' 1*DIGIT ] [ ('e'|'E') ['+'|'-'] 1*DIGIT ]
// Rejects NaN, Infinity, leading '+', leading zeros, ".5", "1.", overflow and non-finite results.
bool JParseNumber(std::string const& s, size_t& i, double& out) {
    size_t start = i;
    size_t p = i;
    if (p < s.size() && s[p] == '-') p++;
    if (p >= s.size()) return false;
    if (s[p] == '0') {
        p++;
        if (p < s.size() && s[p] >= '0' && s[p] <= '9') return false; // leading zero like 01 / -01
    } else if (s[p] >= '1' && s[p] <= '9') {
        p++;
        while (p < s.size() && s[p] >= '0' && s[p] <= '9') p++;
    } else {
        return false;
    }
    if (p < s.size() && s[p] == '.') {
        p++;
        if (p >= s.size() || s[p] < '0' || s[p] > '9') return false; // "1." rejected
        while (p < s.size() && s[p] >= '0' && s[p] <= '9') p++;
    }
    if (p < s.size() && (s[p] == 'e' || s[p] == 'E')) {
        p++;
        if (p < s.size() && (s[p] == '+' || s[p] == '-')) p++;
        if (p >= s.size() || s[p] < '0' || s[p] > '9') return false; // "1e" / "1e+" rejected
        while (p < s.size() && s[p] >= '0' && s[p] <= '9') p++;
    }
    if (p - start > kJsonMaxNumberChars) return false;
    std::string token = s.substr(start, p - start);
    errno = 0;
    char* end = nullptr;
    double d = strtod(token.c_str(), &end);
    if (end != token.c_str() + token.size()) return false;
    if (!std::isfinite(d)) return false;                          // overflow to inf / nan
    if (errno == ERANGE && (d == HUGE_VAL || d == -HUGE_VAL)) return false;
    out = d;
    i = p;
    return true;
}

bool JParseValue(std::string const& s, size_t& i, JVal& out, int depth, size_t& nodes) {
    if (depth > kJsonMaxDepth) return false;
    if (++nodes > kJsonMaxNodes) return false;
    JSkipWs(s, i);
    if (i >= s.size()) return false;
    out = JVal{}; // parsers may reuse the output value; always start clean
    char c = s[i];
    if (c == '{') {
        out.t = JVal::T::Obj;
        i++;
        JSkipWs(s, i);
        if (i < s.size() && s[i] == '}') { i++; return true; }
        while (i < s.size()) {
            JSkipWs(s, i);
            std::string k;
            if (!JParseString(s, i, k)) return false;
            if (k.size() > kJsonMaxKeyBytes) return false;
            // Reject duplicate object keys (ambiguity between parsers/config readers).
            for (auto const& kv : out.o) if (kv.first == k) return false;
            JSkipWs(s, i);
            if (i >= s.size() || s[i] != ':') return false;
            i++;
            JVal v;
            if (!JParseValue(s, i, v, depth + 1, nodes)) return false;
            if (out.o.size() >= kJsonMaxContainerItems) return false;
            out.o.emplace_back(std::move(k), std::move(v));
            JSkipWs(s, i);
            if (i < s.size() && s[i] == ',') { i++; continue; }
            if (i < s.size() && s[i] == '}') { i++; return true; }
            return false;
        }
        return false;
    }
    if (c == '[') {
        out.t = JVal::T::Arr;
        i++;
        JSkipWs(s, i);
        if (i < s.size() && s[i] == ']') { i++; return true; }
        while (i < s.size()) {
            JVal v;
            if (!JParseValue(s, i, v, depth + 1, nodes)) return false;
            if (out.a.size() >= kJsonMaxContainerItems) return false;
            out.a.push_back(std::move(v));
            JSkipWs(s, i);
            if (i < s.size() && s[i] == ',') { i++; continue; }
            if (i < s.size() && s[i] == ']') { i++; return true; }
            return false;
        }
        return false;
    }
    if (c == '"') { out.t = JVal::T::Str; return JParseString(s, i, out.s); }
    if (s.compare(i, 4, "true") == 0) { out.t = JVal::T::Bool; out.b = true; i += 4; return true; }
    if (s.compare(i, 5, "false") == 0) { out.t = JVal::T::Bool; out.b = false; i += 5; return true; }
    if (s.compare(i, 4, "null") == 0) { out.t = JVal::T::Null; i += 4; return true; }
    if (c == '-' || (c >= '0' && c <= '9')) {
        double d = 0;
        if (!JParseNumber(s, i, d)) return false;
        out.t = JVal::T::Num;
        out.n = d;
        return true;
    }
    return false;
}
} // namespace

bool JParseDocument(std::string const& text, JVal& out) {
    size_t i = 0;
    size_t nodes = 0;
    out = JVal{};
    if (!JParseValue(text, i, out, 0, nodes)) { out = JVal{}; return false; }
    JSkipWs(text, i);
    return i == text.size();
}

std::string JEsc(std::string const& in) {
    std::string out;
    out.reserve(in.size() + 8);
    for (unsigned char c : in) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) { char buf[8]; snprintf(buf, sizeof(buf), "\\u%04x", (unsigned)c); out += buf; }
                else out.push_back((char)c);
        }
    }
    return out;
}
