#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFTC="${SWIFTC:-$(xcrun --find swiftc)}"
SDK="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
TARGET="${TARGET:-x86_64-apple-macosx12.0}"
BUILD_DIR="${BUILD_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/commander-macos12.XXXXXX")}"

cleanup() {
    if [[ "${KEEP_BUILD:-0}" != "1" ]]; then
        rm -rf "$BUILD_DIR"
    fi
}
trap cleanup EXIT

compiler_version="$($SWIFTC --version | head -n 1)"
if [[ "$compiler_version" != *"Swift version 6.2"* ]]; then
    echo "error: Swift 6.2 is required; found: $compiler_version" >&2
    exit 2
fi

mkdir -p "$BUILD_DIR"

sources=()
while IFS= read -r source; do
    sources+=("$source")
done < <(find "$ROOT_DIR/Sources/Commander" -type f -name '*.swift' | sort)

echo "Compiler: $compiler_version"
echo "Target:   $TARGET"
echo "SDK:      $SDK"

"$SWIFTC" \
    -swift-version 6 \
    -target "$TARGET" \
    -sdk "$SDK" \
    -parse-as-library \
    -enable-testing \
    -emit-module \
    -emit-library \
    -module-name Commander \
    -emit-module-path "$BUILD_DIR/Commander.swiftmodule" \
    -Xlinker -install_name \
    -Xlinker @rpath/libCommander.dylib \
    -o "$BUILD_DIR/libCommander.dylib" \
    "${sources[@]}"

cat >"$BUILD_DIR/CommanderMacOS12Smoke.swift" <<'SWIFT'
import Darwin
import Foundation
@testable import Commander

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private struct RuntimeOptions: CommanderParsable, Sendable {
    @Flag(name: .shortAndLong, help: "Verbose logging") var verbose = false
    @Option(help: "Output path") var output: String?

    init() {}
}

private struct SampleArguments: CommanderParsable, Sendable {
    @Argument(help: "Working directory") var directory = "."
    @Option(name: .shortAndLong, help: "Target application") var app: String?
    @Flag(name: .long("dry-run")) var dryRun = false
    @OptionGroup var runtime: RuntimeOptions

    init() {}
}

@MainActor
private struct SampleCommand: ParsableCommand {
    static let commandDescription = CommandDescription(
        commandName: "sample",
        abstract: "Monterey smoke test",
        version: "1.0")
}

@main
private enum CommanderMacOS12Smoke {
    @MainActor
    private static func runSampleCommand() async -> Bool {
        var command = SampleCommand()
        do {
            try await command.run()
            return true
        } catch {
            return false
        }
    }

    static func main() async {
        let hostVersion = ProcessInfo.processInfo.operatingSystemVersion
        check(hostVersion.majorVersion >= 12, "runtime host must be macOS 12 or newer")

        let defaultDescription = CommandDescription()
        check(defaultDescription.commandName == nil, "default command name")
        check(defaultDescription.abstract.isEmpty, "default command abstract")
        check(defaultDescription.discussion == nil, "default command discussion")
        check(defaultDescription.subcommands.isEmpty, "default subcommands")
        check(defaultDescription.defaultSubcommand == nil, "default subcommand")

        let builtDescription = MainActorCommandDescription.describe {
            CommandDescription(commandName: "captured", abstract: "Captured")
        }
        check(builtDescription.commandName == "captured", "description builder name")
        check(builtDescription.abstract == "Captured", "description builder abstract")

        let signature = CommandSignature.describe(SampleArguments())
        check(signature.arguments.count == 1, "argument metadata")
        check(signature.options.count == 1, "option metadata")
        check(signature.flags.count == 1, "flag metadata")
        check(signature.optionGroups.count == 1, "option-group metadata")

        let flattened = signature.flattened()
        check(flattened.options.count == 2, "flattened options")
        check(flattened.flags.count == 2, "flattened flags")
        check(flattened.options.contains { definition in
            definition.names.contains(.long("app")) && definition.names.contains(.short("a"))
        }, "short-and-long name normalization")

        let runtimeSignature = CommandSignature().withStandardRuntimeFlags()
        check(runtimeSignature.flags.count == 2, "standard flags")
        check(runtimeSignature.options.count == 1, "standard log-level option")

        let parserSignature = CommandSignature(
            arguments: [ArgumentDefinition(label: "path", help: nil, isOptional: false)],
            options: [
                OptionDefinition(
                    label: "app",
                    names: [.long("app")],
                    help: nil,
                    parsing: .singleValue),
                OptionDefinition(
                    label: "include",
                    names: [.long("include")],
                    help: nil,
                    parsing: .upToNextOption),
                OptionDefinition(
                    label: "rest",
                    names: [.long("rest")],
                    help: nil,
                    parsing: .remaining),
            ],
            flags: [FlagDefinition(
                label: "dryRun",
                names: [.long("dry-run")],
                help: nil)])

        let parser = CommandParser(signature: parserSignature)
        do {
            let parsed = try parser.parse(arguments: [
                "Project", "--app", "Safari", "--dry-run",
                "--include", "one", "two", "--", "tail",
            ])
            check(parsed.positional == ["Project"], "positional parsing")
            check(parsed.options["app"] == ["Safari"], "single option parsing")
            check(parsed.options["include"] == ["one", "two"], "multi-value option parsing")
            check(parsed.options["rest"] == ["tail"], "terminator parsing")
            check(parsed.flags == ["dryRun"], "flag parsing")
        } catch {
            fputs("FAIL: parser threw \(error)\n", stderr)
            exit(1)
        }

        do {
            _ = try parser.parse(arguments: ["--unknown"])
            fputs("FAIL: unknown option was accepted\n", stderr)
            exit(1)
        } catch let error as CommanderError {
            check(error == .unknownOption("--unknown"), "unknown-option error")
        } catch {
            fputs("FAIL: unexpected parser error \(error)\n", stderr)
            exit(1)
        }

        check(
            CommandLineTokenizer.tokenize(["-abc", "--", "tail"]) == [
                .flag(name: "a"), .flag(name: "b"), .flag(name: "c"),
                .terminator, .argument("tail"),
            ],
            "tokenizer")
        check(
            CommandLineTokenizer.tokenize(["-e", "value"]) == [
                .option(name: "e"), .argument("value"),
            ],
            "single short option tokenizer")

        let leaf = CommandDescriptor(
            name: "demo",
            abstract: "",
            discussion: nil,
            signature: parserSignature)
        do {
            let invocation = try Program(descriptors: [leaf]).resolve(argv: [
                "peekaboo", "demo", "Workspace",
            ])
            check(invocation.path == ["demo"], "root command routing")
            check(invocation.parsedValues.positional == ["Workspace"], "root positional value")
        } catch {
            fputs("FAIL: root command routing threw \(error)\n", stderr)
            exit(1)
        }

        do {
            _ = try Program(descriptors: []).resolve(argv: ["unknown"])
            fputs("FAIL: unknown command was accepted\n", stderr)
            exit(1)
        } catch let error as CommanderProgramError {
            check(error == .unknownCommand("unknown"), "unknown-command error")
        } catch {
            fputs("FAIL: unexpected unknown-command error \(error)\n", stderr)
            exit(1)
        }

        let child = CommandDescriptor(
            name: "child",
            abstract: "",
            discussion: nil,
            signature: parserSignature)
        let root = CommandDescriptor(
            name: "root",
            abstract: "",
            discussion: nil,
            signature: CommandSignature(),
            subcommands: [child],
            defaultSubcommandName: "child")
        do {
            let invocation = try Program(descriptors: [root]).resolve(argv: [
                "root", "--app", "Safari", "Workspace",
            ])
            check(invocation.path == ["root", "child"], "default subcommand routing")
            check(invocation.parsedValues.positional == ["Workspace"], "routed positional value")
            check(invocation.parsedValues.options["app"] == ["Safari"], "routed option value")
        } catch {
            fputs("FAIL: program routing threw \(error)\n", stderr)
            exit(1)
        }

        let nested = CommandDescriptor(
            name: "nested",
            abstract: "",
            discussion: nil,
            signature: CommandSignature(),
            subcommands: [child])
        do {
            let invocation = try Program(descriptors: [nested]).resolve(argv: [
                "nested", "child", "Workspace",
            ])
            check(invocation.path == ["nested", "child"], "explicit subcommand routing")
            check(invocation.parsedValues.positional == ["Workspace"], "explicit subcommand value")
        } catch {
            fputs("FAIL: explicit subcommand routing threw \(error)\n", stderr)
            exit(1)
        }

        do {
            _ = try Program(descriptors: [nested]).resolve(argv: ["nested"])
            fputs("FAIL: missing subcommand was accepted\n", stderr)
            exit(1)
        } catch let error as CommanderProgramError {
            check(error == .missingSubcommand(command: "nested"), "missing-subcommand error")
        } catch {
            fputs("FAIL: unexpected missing-subcommand error \(error)\n", stderr)
            exit(1)
        }

        do {
            _ = try Program(descriptors: [nested]).resolve(argv: ["nested", "other"])
            fputs("FAIL: unknown subcommand was accepted\n", stderr)
            exit(1)
        } catch let error as CommanderProgramError {
            check(
                error == .unknownSubcommand(command: "nested", name: "other"),
                "unknown-subcommand error")
        } catch {
            fputs("FAIL: unexpected unknown-subcommand error \(error)\n", stderr)
            exit(1)
        }

        check(Int(argument: "42") == 42, "Int conversion")
        check(Int64(argument: "9001") == 9001, "Int64 conversion")
        check(Double(argument: "2.5") == 2.5, "Double conversion")
        check(Bool(argument: "yes") == true, "Bool true conversion")
        check(Bool(argument: "no") == false, "Bool false conversion")
        check([Int](argument: "1,2,3") == [1, 2, 3], "Array conversion")
        check(CommanderError.missingValue(option: "app").description.contains("app"), "error description")
        check(ValidationError("invalid").errorDescription == "invalid", "localized validation error")
        check(ExitCode.success.rawValue == 0 && ExitCode.failure.rawValue == 1, "exit codes")

        let description = await MainActor.run { SampleCommand.commandDescription }
        check(description.commandName == "sample", "main-actor command metadata")
        check(description.version == "1.0", "command version metadata")
        let commandRan = await runSampleCommand()
        check(commandRan, "main-actor async command execution")

        print("Commander macOS 12 smoke test passed on macOS \(hostVersion.majorVersion).\(hostVersion.minorVersion).\(hostVersion.patchVersion)")
    }
}
SWIFT

"$SWIFTC" \
    -swift-version 6 \
    -target "$TARGET" \
    -sdk "$SDK" \
    -parse-as-library \
    -I "$BUILD_DIR" \
    -L "$BUILD_DIR" \
    -lCommander \
    -Xlinker -rpath \
    -Xlinker "$BUILD_DIR" \
    "$BUILD_DIR/CommanderMacOS12Smoke.swift" \
    -o "$BUILD_DIR/CommanderMacOS12Smoke"

test_sources=()
while IFS= read -r source; do
    test_sources+=("$source")
done < <(find "$ROOT_DIR/Tests/CommanderTests" -type f -name '*.swift' | sort)

resource_dir="$($SWIFTC -print-target-info | python3 -c 'import json,sys; print(json.load(sys.stdin)["paths"]["runtimeResourcePath"])')"
manifest_api="$resource_dir/pm/ManifestAPI"
if [[ -d "$manifest_api/PackageDescription.swiftmodule" ]]; then
    "$SWIFTC" \
        -swift-version 6 \
        -target "$TARGET" \
        -sdk "$SDK" \
        -typecheck \
        -I "$manifest_api" \
        -Xfrontend -package-description-version \
        -Xfrontend 6.0.0 \
        "$ROOT_DIR/Package.swift"
    echo "Package manifest: Swift 6.2 type-check passed"
else
    echo "Package manifest: skipped (PackageDescription module not present)"
fi

testing_dir="$resource_dir/macosx/testing"
testing_plugins="$resource_dir/host/plugins/testing"
if [[ -d "$testing_dir/Testing.swiftmodule" && -d "$testing_plugins" ]]; then
    "$SWIFTC" \
        -swift-version 6 \
        -target "$TARGET" \
        -sdk "$SDK" \
        -enable-testing \
        -typecheck \
        -I "$BUILD_DIR" \
        -I "$testing_dir" \
        -plugin-path "$testing_plugins" \
        "${test_sources[@]}"
    echo "Swift Testing sources: type-check passed"
else
    echo "Swift Testing sources: skipped (Testing module/plugin not present)"
fi

file "$BUILD_DIR/libCommander.dylib" | grep -q 'x86_64'
file "$BUILD_DIR/CommanderMacOS12Smoke" | grep -q 'x86_64'
vtool -show-build "$BUILD_DIR/libCommander.dylib" | grep -Eq 'minos[[:space:]]+12(\.0+)?$'
vtool -show-build "$BUILD_DIR/CommanderMacOS12Smoke" | grep -Eq 'minos[[:space:]]+12(\.0+)?$'
if otool -L "$BUILD_DIR/CommanderMacOS12Smoke" | grep -q 'libTesting'; then
    echo "error: Monterey runtime smoke test unexpectedly links libTesting" >&2
    exit 1
fi

"$BUILD_DIR/CommanderMacOS12Smoke"
echo "Commander Swift 6.2 / x86_64 macOS 12 compatibility checks passed."
