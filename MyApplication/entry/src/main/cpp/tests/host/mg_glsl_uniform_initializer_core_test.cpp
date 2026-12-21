#include "uniform_defaults.h"

#include <cstddef>
#include <cstdlib>
#include <iostream>
#include <string>

namespace {

int g_checks = 0;

void Require(bool condition, const char* message) {
    ++g_checks;
    if (condition) return;
    std::cerr << "mg_glsl_uniform_initializer_core_test: FAIL: " << message << '\n';
    std::exit(1);
}

void RequireEqual(const std::string& actual, const std::string& expected, const char* message) {
    ++g_checks;
    if (actual == expected) return;
    std::cerr << "mg_glsl_uniform_initializer_core_test: FAIL: " << message << "\n--- expected ---\n"
              << expected << "\n--- actual ---\n"
              << actual << "\n----------------\n";
    std::exit(1);
}

// ---------------------------------------------------------------------------
// The implementation this pass replaced, copied so the fixtures can be proved
// to cover the actual defect
// ---------------------------------------------------------------------------
// A test that only shows the new code behaving well proves nothing about the
// bug: a fixture that the old code also handled correctly would pass just as
// happily. So the corruption is reproduced here, from the previous algorithm,
// and asserted. If the copy below ever stops producing the broken shape, the
// fixture has drifted away from the defect and the regression test above it is
// worthless.
//
// Faithful to the original in the two respects that matter: `uniform` is matched
// as a substring at any character position, and a declaration is deemed to have
// an initializer if any `=` appears before the next `;`. The character
// classification is spelled out rather than taken from <cctype> only to keep the
// host build warning-clean; every fixture here is ASCII, so the behaviour is the
// same.
bool LegacyIsSpace(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f';
}

bool LegacyIsNameChar(char c) {
    return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
}

std::string LegacyProcessUniformDeclarations(const std::string& glslCode) {
    std::string result;
    std::size_t scan_pos = 0;
    std::size_t chunk_start = 0;
    const std::size_t length = glslCode.length();
    const char* const precision_kws[] = {"highp", "lowp", "mediump"};
    const std::size_t precision_lens[] = {5, 4, 7};

    result.reserve(glslCode.length());

    while (scan_pos < length) {
        if (glslCode.compare(scan_pos, 7, "uniform") == 0) {
            if (scan_pos > chunk_start) {
                result.append(glslCode, chunk_start, scan_pos - chunk_start);
            }

            const std::size_t decl_start = scan_pos;
            scan_pos += 7;

            std::string precision;
            std::string type;
            bool found_precision = false;

            while (scan_pos < length) {
                while (scan_pos < length && LegacyIsSpace(glslCode[scan_pos])) ++scan_pos;

                for (std::size_t k = 0; k < 3; ++k) {
                    if (glslCode.compare(scan_pos, precision_lens[k], precision_kws[k]) == 0) {
                        precision = std::string(" ") + precision_kws[k];
                        scan_pos += precision_lens[k];
                        found_precision = true;
                        break;
                    }
                }
                if (found_precision) break;

                const std::size_t type_start = scan_pos;
                while (scan_pos < length && LegacyIsNameChar(glslCode[scan_pos])) ++scan_pos;
                type = glslCode.substr(type_start, scan_pos - type_start);
                break;
            }

            while (scan_pos < length) {
                while (scan_pos < length && LegacyIsSpace(glslCode[scan_pos])) ++scan_pos;

                bool found = false;
                for (std::size_t k = 0; k < 3; ++k) {
                    if (glslCode.compare(scan_pos, precision_lens[k], precision_kws[k]) == 0) {
                        if (precision.empty()) precision = std::string(" ") + precision_kws[k];
                        scan_pos += precision_lens[k];
                        found = true;
                        break;
                    }
                }
                if (!found) break;
            }

            if (type.empty()) {
                const std::size_t type_start = scan_pos;
                while (scan_pos < length && LegacyIsNameChar(glslCode[scan_pos])) ++scan_pos;
                type = glslCode.substr(type_start, scan_pos - type_start);
            }

            while (scan_pos < length && LegacyIsSpace(glslCode[scan_pos])) ++scan_pos;
            const std::size_t name_start = scan_pos;
            while (scan_pos < length && LegacyIsNameChar(glslCode[scan_pos])) ++scan_pos;
            const std::string name = glslCode.substr(name_start, scan_pos - name_start);

            std::size_t decl_end = glslCode.find(';', scan_pos);
            if (decl_end == std::string::npos)
                decl_end = length;
            else
                ++decl_end;
            const bool has_initializer = (glslCode.find('=', scan_pos) < decl_end);
            if (has_initializer) {
                result.append("uniform").append(precision).append(" ").append(type).append(" ").append(name).append(
                    ";");
            } else {
                result.append(glslCode, decl_start, decl_end - decl_start);
            }

            scan_pos = chunk_start = decl_end;
        } else {
            ++scan_pos;
        }
    }

    if (chunk_start < length) {
        result.append(glslCode, chunk_start, length - chunk_start);
    }

    return result;
}

// The shape SPIRV-Cross emits for Minecraft 26.3 snapshot 9's terrain fragment
// shaders: a UBO instance called `_uniform_instance_00_01`, read in an `if`
// condition, with local declarations immediately inside the branch. Every
// element here is load bearing -- remove the `==`, the leading `_`, or the local
// declaration and the old algorithm no longer corrupts it.
const char* const kSnapshot9Branch =
    "void main()\n"
    "{\n"
    "    if (_uniform_instance_00_01.UseRgss == 1)\n"
    "    {\n"
    "        highp vec2 param = gl_FragCoord.xy;\n"
    "        highp vec2 param_2 = param;\n"
    "        fragColor = vec4(param_2, 0.0, 1.0);\n"
    "    }\n"
    "    else\n"
    "    {\n"
    "        fragColor = vec4(0.0);\n"
    "    }\n"
    "}\n";

void NegativeControl_LegacyReallyCorruptsTheFixture() {
    const std::string broken = LegacyProcessUniformDeclarations(kSnapshot9Branch);
    Require(broken.find("if (_uniform _instance_00_01 ;") != std::string::npos,
            "negative control: the previous implementation no longer produces the corrupted branch, so the fixture "
            "no longer covers the defect");
    Require(broken.find("highp vec2 param = gl_FragCoord.xy;") == std::string::npos,
            "negative control: the previous implementation should have swallowed the first local declaration");
    Require(broken.find("else") != std::string::npos,
            "negative control: the stray 'else' is part of the reported failure and must still be present");
    Require(broken != std::string(kSnapshot9Branch), "negative control: the previous implementation left the fixture "
                                                     "unchanged, which contradicts the reported failure");
}

void Snapshot9BranchIsLeftAlone() {
    const std::string r = process_uniform_declarations(kSnapshot9Branch);
    RequireEqual(r, std::string(kSnapshot9Branch), "snapshot 9 branch must pass through byte for byte");
}

void IdentifiersContainingTheKeywordAreNotTheKeyword() {
    const char* const cases[] = {
        "highp float x = _uniform_instance_00_01.a;\n",
        "bool b = nonuniform == 1;\n",
        "highp float u = uniformity = 2.0;\n",
        "highp float v = my_uniform = 3.0;\n",
        "highp float w = uniforms[0] = 4.0;\n",
        "highp float q = uniform0 = 5.0;\n",
    };
    for (const char* const text : cases) {
        const std::string r = process_uniform_declarations(text);
        RequireEqual(r, std::string(text), "an identifier merely containing 'uniform' must be untouched");
    }
}

void KeywordInsideCommentsAndDirectivesIsText() {
    const char* const cases[] = {
        "// uniform highp float a = 1.0;\n",
        "/* uniform highp float b = 2.0; */\n",
        "/*\n * uniform highp float c = 3.0;\n */\n",
        "#define FAKE uniform highp float d = 4.0;\n",
        "#define SPLIT uniform highp \\\n    float e = 5.0;\n",
        "int a; /* trailing */\n#define AFTER_COMMENT uniform highp float f = 6.0;\n",
        "// continued \\\nuniform highp float g = 7.0;\n",
    };
    for (const char* const text : cases) {
        const std::string r = process_uniform_declarations(text);
        RequireEqual(r, std::string(text), "'uniform' inside a comment or a directive is not a declaration");
    }
}

void TheCompatibilityDutyStillHappens() {
    const std::string r = process_uniform_declarations("precision highp float;\n"
                                                "uniform highp float uAlpha = 1.0;\n"
                                                "void main() { fragColor = vec4(uAlpha); }\n");
    RequireEqual(r,
                 std::string("precision highp float;\n"
                             "uniform highp float uAlpha;\n"
                             "void main() { fragColor = vec4(uAlpha); }\n"),
                 "a real uniform initializer must be removed and nothing else");
}

void DeclarationsWithoutInitializersAreIdentity() {
    const char* const text = "uniform highp vec4 uColor;\n"
                             "uniform sampler2D Sampler0;\n"
                             "uniform highp mat4 uModelViewMat;\n";
    const std::string r = process_uniform_declarations(text);
    RequireEqual(r, std::string(text), "declarations already in ES form must not be rewritten");
}

void ArraySuffixesAreSupported() {
    const std::string r = process_uniform_declarations(
        "uniform highp vec4 uArr[4] = vec4[4](vec4(0.0), vec4(1.0), vec4(2.0), vec4(3.0));\n"
        "uniform highp float uGrid[2][3] = float[2][3](float[3](0.0, 1.0, 2.0), float[3](3.0, 4.0, 5.0));\n");
    RequireEqual(r,
                 std::string("uniform highp vec4 uArr[4];\n"
                             "uniform highp float uGrid[2][3];\n"),
                 "array declarators keep their suffixes and lose only the initializer");
}

// Commas belong to the initializer expression here, not to a second declarator.
// The distinction is the difference between stripping an initializer and
// deleting a variable.
void CommasInsideAnInitializerExpressionAreNotDeclarators() {
    const std::string r = process_uniform_declarations(
        "uniform highp vec4 uTint = vec4(1.0, 0.5, 0.25, 1.0);\n"
        "uniform highp mat2 uRot = mat2(vec2(1.0, 0.0), vec2(0.0, 1.0));\n");
    RequireEqual(r,
                 std::string("uniform highp vec4 uTint;\n"
                             "uniform highp mat2 uRot;\n"),
                 "commas nested inside the initializer must not end the declaration");
}

void CommentBetweenDeclaratorAndEqualsIsPreserved() {
    const std::string r = process_uniform_declarations("uniform highp float a /* keep me */ = 1.0;\n");
    RequireEqual(r, std::string("uniform highp float a /* keep me */ ;\n"),
                 "a comment inside the declaration must survive the rewrite");
}

void InterfaceBlocksAreDeclinedQuietly() {
    const char* const text = "layout(std140) uniform _uniform_instance_00_01_type\n"
                             "{\n"
                             "    int UseRgss;\n"
                             "    highp float Scale;\n"
                             "} _uniform_instance_00_01;\n";
    const std::string r = process_uniform_declarations(text);
    RequireEqual(r, std::string(text), "a uniform block must pass through unchanged");
}

void MultipleDeclaratorsKeepEveryVariable() {
    // 2.0.1 能逐项剥离，保留无初值项与后续变量，不再需要拒绝整个合法声明。
    const std::string r = process_uniform_declarations("uniform highp float a = 1.0, b, c = 2.0;\n");
    RequireEqual(r, std::string("uniform highp float a, b, c;\n"), "all declarators must remain");

}

void PreprocessorInsideADeclarationIsDeclined() {
    const char* const text = "uniform highp float a =\n"
                             "#ifdef FOO\n"
                             "    1.0\n"
                             "#else\n"
                             "    2.0\n"
                             "#endif\n"
                             ";\n";
    const std::string r = process_uniform_declarations(text);
    RequireEqual(r, std::string(text), "a declaration spanning directives must not be rewritten");
}

void UnterminatedDeclarationIsDeclined() {
    const char* const text = "uniform highp float a = 1.0";
    const std::string r = process_uniform_declarations(text);
    RequireEqual(r, std::string(text), "a declaration with no terminating ';' must not be rewritten");
}

void UnterminatedBlockCommentIsDeclined() {
    const char* const text = "uniform highp float a = 1.0;\n/* never closed\nuniform highp float b = 2.0;\n";
    const std::string r = process_uniform_declarations(text);
    RequireEqual(r,
                 std::string("uniform highp float a;\n/* never closed\nuniform highp float b = 2.0;\n"),
                 "text after an unterminated comment is comment, so only the first declaration is rewritten");
}

void KeywordInsideABlockOrParameterListIsNeverRewritten() {
    const char* const cases[] = {
        "void main()\n{\n    uniform highp float x = 1.0;\n}\n",
        "void f(uniform highp float x)\n{\n}\n",
        "highp float k[2] = float[2](uniform_a = 1.0, 2.0);\n",
    };
    for (std::size_t k = 0; k < 3; ++k) {
        const std::string r = process_uniform_declarations(cases[k]);
        RequireEqual(r, std::string(cases[k]), "a 'uniform' that is not at global scope must not be rewritten");
    }
}

// The whole translation unit, in the order and shape the reported failure had:
// UBO block, plain uniforms, one uniform that really does carry an initializer,
// and the branch that used to be destroyed.
void WholeShaderEndToEnd() {
    const std::string input = std::string("#version 320 es\n"
                                          "precision highp float;\n"
                                          "\n"
                                          "layout(std140) uniform _uniform_instance_00_01_type\n"
                                          "{\n"
                                          "    int UseRgss;\n"
                                          "} _uniform_instance_00_01;\n"
                                          "\n"
                                          "uniform sampler2D Sampler0;\n"
                                          "uniform highp float uFade = 0.5;\n"
                                          "\n"
                                          "layout(location = 0) out highp vec4 fragColor;\n"
                                          "\n") +
                              kSnapshot9Branch;
    const std::string expected = std::string("#version 320 es\n"
                                             "precision highp float;\n"
                                             "\n"
                                             "layout(std140) uniform _uniform_instance_00_01_type\n"
                                             "{\n"
                                             "    int UseRgss;\n"
                                             "} _uniform_instance_00_01;\n"
                                             "\n"
                                             "uniform sampler2D Sampler0;\n"
                                             "uniform highp float uFade;\n"
                                             "\n"
                                             "layout(location = 0) out highp vec4 fragColor;\n"
                                             "\n") +
                                 kSnapshot9Branch;

    const std::string r = process_uniform_declarations(input);
    RequireEqual(r, expected, "end-to-end rewrite of a snapshot 9 shaped translation unit");

    // The four identifiers the driver complained about must all still be there.
    Require(r.find("_uniform_instance_00_01.UseRgss == 1") != std::string::npos,
            "the branch condition must survive");
    Require(r.find("highp vec2 param = gl_FragCoord.xy;") != std::string::npos,
            "the first local declaration must survive");
    Require(r.find("highp vec2 param_2 = param;") != std::string::npos,
            "the second local declaration must survive");
    Require(r.find("    else\n") != std::string::npos, "the else branch must keep its syntactic context");
    Require(r.find("if (_uniform _instance_") == std::string::npos,
            "the corrupted shape must not appear anywhere in the output");

    // Running the pass over its own output must change nothing further.
    const std::string again = process_uniform_declarations(r);
    RequireEqual(again, r, "the pass must be idempotent");
}

void DegenerateInputs() {
    const char* const cases[] = {"", "uniform", "uniform ", "uniform;", "uniform x;", "uniform =", "u", ";", "{}",
                                 "uniform highp float"};
    for (const char* const text : cases) {
        const std::string r = process_uniform_declarations(text);
        RequireEqual(r, std::string(text), "degenerate input must be returned unchanged");
    }
}

} // namespace

int main() {
    NegativeControl_LegacyReallyCorruptsTheFixture();
    Snapshot9BranchIsLeftAlone();
    IdentifiersContainingTheKeywordAreNotTheKeyword();
    KeywordInsideCommentsAndDirectivesIsText();
    TheCompatibilityDutyStillHappens();
    DeclarationsWithoutInitializersAreIdentity();
    ArraySuffixesAreSupported();
    CommasInsideAnInitializerExpressionAreNotDeclarators();
    CommentBetweenDeclaratorAndEqualsIsPreserved();
    InterfaceBlocksAreDeclinedQuietly();
    MultipleDeclaratorsKeepEveryVariable();
    PreprocessorInsideADeclarationIsDeclined();
    UnterminatedDeclarationIsDeclined();
    UnterminatedBlockCommentIsDeclined();
    KeywordInsideABlockOrParameterListIsNeverRewritten();
    WholeShaderEndToEnd();
    DegenerateInputs();

    std::cout << "mg_glsl_uniform_initializer_core_test: PASS (" << g_checks << " checks)\n";
    return 0;
}
