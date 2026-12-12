// Smoke test for a packaged Minion Hermes SDK. Creates runtimes the way Minion does
// (packages/native/javascript/hermes.cpp in minion-js), runs smoke.js from source and from
// hermesc bytecode and compares the results.
//
// Usage: hermes_smoke <smoke.js> <smoke.hbc>
// Exit codes: 0 passed, 1 failed, 2 the bytecode version does not match hermesvm.dll.

#include <hermes/hermes.h>
#include <jsi/instrumentation.h>
#include <jsi/jsi.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace jsi = facebook::jsi;
using facebook::hermes::HermesRuntime;
using facebook::hermes::IHermesRootAPI;

namespace {

constexpr uint64_t kBytecodeMagic = 0x1F1903C103BC1FC6;
int failures = 0;

void fail(const std::string &message) {
    std::fprintf(stderr, "FAIL: %s\n", message.c_str());
    ++failures;
}

void pass(const std::string &message) {
    std::printf("ok: %s\n", message.c_str());
}

std::vector<uint8_t> read_file(const std::string &path) {
    std::ifstream file(path, std::ios::binary);

    if (!file) throw std::runtime_error("cannot read " + path);

    return {std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
}

class Buffer final : public jsi::Buffer {
  public:
    explicit Buffer(std::vector<uint8_t> data) : data_(std::move(data)) {}

    size_t size() const override { return data_.size(); }
    const uint8_t *data() const override { return data_.data(); }

  private:
    std::vector<uint8_t> data_;
};

// The configuration of Minion's JS_NewContext.
std::unique_ptr<HermesRuntime> make_runtime() {
    auto gc = hermes::vm::GCConfig::Builder()
                  .withInitHeapSize(16 * 1024 * 1024)
                  .withMaxHeapSize(256 * 1024 * 1024)
                  .build();
    auto config = hermes::vm::RuntimeConfig::Builder()
                      .withGCConfig(gc)
                      .withMicrotaskQueue(true)
                      .withES6BlockScoping(true)
                      .withOptimizedEval(true)
                      .withAsyncBreakCheckInEval(true)
                      .build();

    return facebook::hermes::makeHermesRuntime(config);
}

void install_host(jsi::Runtime &rt) {
    auto add = jsi::Function::createFromHostFunction(
        rt, jsi::PropNameID::forAscii(rt, "nativeAdd"), 2,
        [](jsi::Runtime &rt, const jsi::Value &, const jsi::Value *args, size_t count) {
            if (count != 2) throw jsi::JSError(rt, "nativeAdd takes two numbers");

            return jsi::Value(args[0].asNumber() + args[1].asNumber());
        });

    rt.global().setProperty(rt, "nativeAdd", add);
}

// Runs smoke.js in a fresh runtime. Returns JSON.stringify(globalThis.smoke) once the
// microtasks have run.
std::string run(const char *label, const std::shared_ptr<const jsi::Buffer> &code) {
    auto runtime = make_runtime();
    jsi::Runtime &rt = *runtime;

    install_host(rt);
    rt.evaluateJavaScript(code, "smoke.js");
    rt.drainMicrotasks();
    runtime->instrumentation().collectGarbage("smoke");

    auto stringify =
        rt.global().getPropertyAsObject(rt, "JSON").getPropertyAsFunction(rt, "stringify");
    auto json = stringify.call(rt, rt.global().getProperty(rt, "smoke")).asString(rt).utf8(rt);

    std::printf("%s: %s\n", label, json.c_str());

    if (json.find("\"asynchronous\":\"1+2\"") == std::string::npos)
        fail(std::string(label) + ": the async function did not finish after drainMicrotasks");
    else if (json.find("\"fibonacci25\":75025") == std::string::npos)
        fail(std::string(label) + ": wrong fibonacci25");
    else
        pass(std::string(label) + " run");

    return json;
}

// Checks the header of a bytecode file and reports a version mismatch plainly.
bool check_bytecode(IHermesRootAPI &api, const std::vector<uint8_t> &bytes,
                    const std::string &path) {
    uint64_t magic = 0;
    uint32_t version = 0;

    if (bytes.size() >= sizeof(magic) + sizeof(version)) {
        std::memcpy(&magic, bytes.data(), sizeof(magic));
        std::memcpy(&version, bytes.data() + sizeof(magic), sizeof(version));
    }

    if (magic != kBytecodeMagic) {
        fail(path + " is not Hermes bytecode");
        return false;
    }

    const uint32_t expected = api.getBytecodeVersion();

    if (version != expected) {
        std::fprintf(stderr,
                     "FAIL: bytecode version mismatch: %s is HBC version %u, but hermesvm.dll "
                     "runs HBC version %u. Compile with the hermes-compiler that matches the "
                     "SDK's Hermes revision.\n",
                     path.c_str(), version, expected);
        std::exit(2);
    }

    std::string error;

    if (!api.isHermesBytecode(bytes.data(), bytes.size()) ||
        !api.hermesBytecodeSanityCheck(bytes.data(), bytes.size(), &error)) {
        fail(path + " failed the bytecode sanity check: " + error);
        return false;
    }

    pass(path + " is HBC version " + std::to_string(version));
    return true;
}

void check_js_error() {
    auto runtime = make_runtime();
    jsi::Runtime &rt = *runtime;

    try {
        rt.evaluateJavaScript(std::make_shared<jsi::StringBuffer>("throw new TypeError('boom')"),
                              "throw.js");
        fail("a JS exception did not reach the host");
    } catch (const jsi::JSError &error) {
        if (error.getMessage() == "boom")
            pass("jsi::JSError from hermesvm.dll caught in the host");
        else
            fail("unexpected JSError message: " + error.getMessage());
    }
}

void check_sampling_profiler(IHermesRootAPI &api) {
    auto runtime = make_runtime();
    jsi::Runtime &rt = *runtime;
    const auto trace = std::filesystem::temp_directory_path() / "hermes-smoke-profile.json";

    runtime->registerForProfiling();
    api.enableSamplingProfiler(1000);
    rt.evaluateJavaScript(
        std::make_shared<jsi::StringBuffer>(
            "let sum = 0; for (let i = 0; i < 3e6; i++) sum += Math.sqrt(i); sum"),
        "profile.js");
    api.disableSamplingProfiler();
    api.dumpSampledTraceToFile(trace.string());
    runtime->unregisterForProfiling();

    std::error_code error;
    const auto size = std::filesystem::file_size(trace, error);

    if (!error && size > 0)
        pass("sampling profiler wrote " + std::to_string(size) + " bytes");
    else
        fail("the sampling profiler wrote no trace");

    std::filesystem::remove(trace, error);
}

} // namespace

int main(int argc, char **argv) {
    if (argc != 3) {
        std::fprintf(stderr, "usage: hermes_smoke <smoke.js> <smoke.hbc>\n");
        return 1;
    }

    try {
        auto *api = jsi::castInterface<IHermesRootAPI>(facebook::hermes::makeHermesRootAPI());

        if (!api) {
            fail("makeHermesRootAPI() does not provide IHermesRootAPI");
            return 1;
        }

        std::printf("%s, HBC version %u\n", make_runtime()->description().c_str(),
                    api->getBytecodeVersion());

        const auto bytecode = read_file(argv[2]);

        if (!check_bytecode(*api, bytecode, argv[2])) return 1;

        const auto from_source = run("source", std::make_shared<Buffer>(read_file(argv[1])));
        const auto from_bytecode = run("bytecode", std::make_shared<Buffer>(bytecode));

        if (from_source == from_bytecode)
            pass("source and bytecode agree");
        else
            fail("source and bytecode results differ");

        check_js_error();
        check_sampling_profiler(*api);
    } catch (const jsi::JSError &error) {
        fail("JavaScript error: " + error.getMessage() + "\n" + error.getStack());
    } catch (const std::exception &error) {
        fail(error.what());
    }

    if (failures) {
        std::fprintf(stderr, "%d check(s) failed\n", failures);
        return 1;
    }

    std::printf("All checks passed\n");
    return 0;
}
