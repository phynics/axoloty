#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Compile and partially link the portable Axoloty Core profile as Embedded
# Swift. This gate deliberately owns no firmware project, SDK, broker, or
# hardware state. It proves the dependency order used by a downstream Core
# consumer, expands a real StaticIoActor declaration with the production macro
# plugin, and retains the RISC-V and host parser probes from the retired
# AxolotyWire-only gate.

set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root_dir=$(CDPATH= cd -- "$script_dir/../../.." && pwd)

command -v swift >/dev/null 2>&1 || {
    echo "FAIL: swift is required to run the Embedded consumer preparation command" >&2
    exit 1
}
command -v swiftc >/dev/null 2>&1 || {
    echo "FAIL: swiftc is required for the Embedded Swift Core check" >&2
    exit 1
}
command -v node >/dev/null 2>&1 || {
    echo "FAIL: node is required to read the preparation report" >&2
    exit 1
}
command -v realpath >/dev/null 2>&1 || {
    echo "FAIL: realpath is required to validate Core and scratch boundaries" >&2
    exit 1
}
command -v nm >/dev/null 2>&1 || {
    echo "FAIL: nm is required to inspect the Embedded Swift partial link" >&2
    exit 1
}
command -v clang >/dev/null 2>&1 || {
    echo "FAIL: clang is required for the host parser probe" >&2
    exit 1
}

# The selected Core checkout is an explicit boundary. The default is useful
# for the repository's ordinary check, while callers may point this gate at a
# separate clean checkout or worktree.
AXOLOTY_SOURCE_DIR=${AXOLOTY_SOURCE_DIR:-$root_dir}
export AXOLOTY_SOURCE_DIR
source_root=$(CDPATH= cd -- "$AXOLOTY_SOURCE_DIR" && pwd -P)

path_is_inside_source() {
    candidate=$(realpath -m -- "$1")
    case "$candidate" in
        "$source_root"|"$source_root"/*) return 0 ;;
        *) return 1 ;;
    esac
}

# Keep all generated compiler and macro state in a caller-owned temporary
# tree. In particular, do not use the firmware build directory or a package's
# implicit .build directory for this Core-only proof.
# The repository container sets TMPDIR under the mounted Core checkout for
# bridge artifacts. That location is intentionally invalid for the public
# consumer command, so use an independent caller-owned default unless the
# caller supplies an explicit absolute directory.
scratch_parent=${AXOLOTY_EMBEDDED_CORE_CHECK_DIR:-/tmp/axoloty-embedded-core}
case "$scratch_parent" in
    /*) ;;
    *)
        echo "FAIL: AXOLOTY_EMBEDDED_CORE_CHECK_DIR must be absolute: $scratch_parent" >&2
        exit 1
        ;;
esac
if path_is_inside_source "$scratch_parent"; then
    if [ -n "${AXOLOTY_EMBEDDED_CORE_CHECK_DIR:-}" ]; then
        echo "FAIL: AXOLOTY_EMBEDDED_CORE_CHECK_DIR must be outside AXOLOTY_SOURCE_DIR: $scratch_parent" >&2
        exit 1
    fi
    scratch_parent=/tmp/axoloty-embedded-core
fi
mkdir -p -- "$scratch_parent"
workdir=$(mktemp -d "$scratch_parent/run.XXXXXX")
trap 'rm -rf -- "$workdir"' EXIT HUP INT TERM

compiler_dir="$workdir/compiler"
macro_scratch="$workdir/macro-tools"
preparation_report="$workdir/preparation.json"
mkdir -p -- "$compiler_dir" "$macro_scratch"

echo "Preparing Core consumer tools through axoloty-tool..."
tool=${AXOLOTY_TOOL:-/opt/axoloty/bin/axoloty-tool}
"$tool" embedded consumer prepare \
    --scratch "$macro_scratch" \
    --output "$preparation_report" \
    >"$workdir/preparation.stdout"
[ -s "$preparation_report" ] || {
    echo "FAIL: consumer preparation did not produce a report" >&2
    exit 1
}

json_field() {
    field=$1
    node -e 'const fs=require("fs"); const value=JSON.parse(fs.readFileSync(process.argv[1], "utf8")); let current=value; for (const key of process.argv[2].split(".")) current=current[key]; if (typeof current === "boolean") process.stdout.write(current ? "true" : "false"); else if (Array.isArray(current)) process.stdout.write(current.join("\n")); else process.stdout.write(String(current));' "$preparation_report" "$field"
}

json_has() {
    field=$1
    node -e 'const fs=require("fs"); const value=JSON.parse(fs.readFileSync(process.argv[1], "utf8")); let current=value; for (const key of process.argv[2].split(".")) { if (current === null || typeof current !== "object" || !(key in current)) process.exit(1); current=current[key]; } process.exit(0);' "$preparation_report" "$field"
}

test "$(json_field status)" = prepared || { echo "FAIL: preparation status is not prepared" >&2; exit 1; }
test "$(json_field core.dirty)" = false || { echo "FAIL: Core checkout is dirty" >&2; exit 1; }
test "$(json_field core.sourceDir)" = "$AXOLOTY_SOURCE_DIR" || { echo "FAIL: preparation report selected a different Core root" >&2; exit 1; }

source_root=$(json_field core.sourceDir)
# The preparation report omits `jsonCore` for a CBOR-only contract. Build the
# trait-selected profile: keep the JSON parser and its probes only when the
# contract declares a profile that requires it.
if json_has jsonCore; then
    json_core_dir=$(json_field jsonCore.sourceDir)
else
    json_core_dir=
fi
macro_tool=$(json_field staticRuntimeMacro.executable)
macro_scratch=$(json_field staticRuntimeMacro.scratchDir)
package_names=$(node -e 'const fs=require("fs"); const value=JSON.parse(fs.readFileSync(process.argv[1], "utf8")); process.stdout.write(value.portablePackages.map(item => item.name).join(","));' "$preparation_report")
[ "$package_names" = "AxolotyWire,AxolotyObjectModel,AxolotyProtocol,AxolotyCoatyModels,AxolotyStaticRuntime" ] || {
    echo "FAIL: preparation report portable package order is invalid" >&2
    exit 1
}
AXOLOTY_WIRE_SOURCE_DIR=$(json_field portablePackages.0.sourcePath)
AXOLOTY_OBJECT_MODEL_SOURCE_DIR=$(json_field portablePackages.1.sourcePath)
AXOLOTY_PROTOCOL_SOURCE_DIR=$(json_field portablePackages.2.sourcePath)
AXOLOTY_COATY_MODELS_SOURCE_DIR=$(json_field portablePackages.3.sourcePath)
AXOLOTY_STATIC_RUNTIME_SOURCE_DIR=$(json_field portablePackages.4.sourcePath)
export AXOLOTY_WIRE_SOURCE_DIR AXOLOTY_OBJECT_MODEL_SOURCE_DIR AXOLOTY_PROTOCOL_SOURCE_DIR AXOLOTY_COATY_MODELS_SOURCE_DIR AXOLOTY_STATIC_RUNTIME_SOURCE_DIR
fixture="$source_root/Tests/Support/fixtures/StaticIoActorEmbeddedConsumer.swift"
[ -f "$fixture" ] || {
    echo "FAIL: Embedded Swift consumer fixture is missing: $fixture" >&2
    exit 1
}

if [ -n "$json_core_dir" ] && [ ! -d "$json_core_dir" ]; then
    echo "FAIL: resolved swift-json _JSONCore source is missing: $json_core_dir" >&2
    exit 1
fi

compile_json_core() {
    set --
    for source in "$json_core_dir"/*.swift "$json_core_dir"/Parser/*.swift "$json_core_dir"/SIMD/*.swift; do
        [ -f "$source" ] || continue
        set -- "$@" "$source"
    done
    [ "$#" -gt 0 ] || {
        echo "FAIL: no _JSONCore source files found at $json_core_dir" >&2
        exit 1
    }

    echo "Compiling _JSONCore as Embedded Swift..."
    swiftc \
        -target riscv32-none-none-eabi \
        -swift-version 6 \
        -enable-experimental-feature Embedded \
        -enable-experimental-feature Lifetimes \
        -package-name IkigaJSON \
        -parse-as-library -Osize -wmo \
        -module-name _JSONCore \
        -emit-module -emit-module-path "$workdir/_JSONCore.swiftmodule" \
        -c "$@" \
        -o "$workdir/_JSONCore.o"
}

compile_module() {
    module_name=$1
    module_dir=$2
    shift 2

    set --
    for source in "$module_dir"/*.swift; do
        [ -f "$source" ] || continue
        set -- "$@" "$source"
    done
    [ "$#" -gt 0 ] || {
        echo "FAIL: no Swift sources found for $module_name at $module_dir" >&2
        exit 1
    }

    echo "Compiling $module_name as Embedded Swift..."
    if [ "$module_name" = AxolotyStaticRuntime ]; then
        swiftc \
            -target riscv32-none-none-eabi \
            -swift-version 6 \
            -enable-experimental-feature Embedded \
            -enable-experimental-feature Lifetimes \
            -parse-as-library -Osize -wmo \
            -warnings-as-errors \
            -module-name "$module_name" \
            -load-plugin-executable "$macro_tool#AxolotyStaticRuntimeMacrosImplementation" \
            -I "$workdir" \
            -emit-module -emit-module-path "$workdir/$module_name.swiftmodule" \
            -c "$@" \
            -o "$workdir/$module_name.o"
    else
        swiftc \
            -target riscv32-none-none-eabi \
            -swift-version 6 \
            -enable-experimental-feature Embedded \
            -enable-experimental-feature Lifetimes \
            -parse-as-library -Osize -wmo \
            -module-name "$module_name" \
            -I "$workdir" \
            -emit-module -emit-module-path "$workdir/$module_name.swiftmodule" \
            -c "$@" \
            -o "$workdir/$module_name.o"
    fi
}

if [ -n "$json_core_dir" ]; then
    compile_json_core
fi
compile_module AxolotyWire "$AXOLOTY_WIRE_SOURCE_DIR"
compile_module AxolotyObjectModel "$AXOLOTY_OBJECT_MODEL_SOURCE_DIR"
compile_module AxolotyProtocol "$AXOLOTY_PROTOCOL_SOURCE_DIR"
compile_module AxolotyCoatyModels "$AXOLOTY_COATY_MODELS_SOURCE_DIR"
compile_module AxolotyStaticRuntime "$AXOLOTY_STATIC_RUNTIME_SOURCE_DIR"

link_probe="$source_root/Tests/Support/fixtures/embedded-swift-link-probe.swift"
parser_probe="$source_root/Tests/Support/fixtures/embedded-swift-parser-probe.swift"
host_shims="$source_root/Tests/Support/fixtures/embedded-swift-host-shims.c"
for probe_source in "$link_probe" "$parser_probe" "$host_shims"; do
    [ -f "$probe_source" ] || {
        echo "FAIL: Embedded Swift probe source is missing: $probe_source" >&2
        exit 1
    }
done

echo "Compiling the AxolotyWire RISC-V link probe..."
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -enable-experimental-feature StrictConcurrency \
    -parse-as-library -Osize -wmo \
    -I "$workdir" \
    -c "$link_probe" \
    -o "$workdir/embedded-wire-link-probe.o"

echo "Compiling the real StaticIoActor Embedded consumer..."
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -parse-as-library -Osize -wmo \
    -load-plugin-executable "$macro_tool#AxolotyStaticRuntimeMacrosImplementation" \
    -I "$workdir" \
    -c "$fixture" \
    -o "$workdir/StaticIoActorEmbeddedConsumer.o"

find_riscv_linker() {
    swiftc_bin=$(CDPATH= cd -- "$(dirname -- "$(command -v swiftc)")" && pwd)
    for candidate in \
        "$swiftc_bin/ld.lld" \
        "$swiftc_bin/../lib/llvm/bin/ld.lld" \
        /usr/lib/swift/llvm/bin/ld.lld \
        /usr/local/swift/usr/bin/ld.lld \
        /usr/bin/ld.lld; do
        if [ -x "$candidate" ]; then
            # Preserve the ld.lld invocation name. Resolving this symlink to
            # the generic `lld` driver loses its Unix-linker mode.
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    linker_from_path=$(command -v ld.lld 2>/dev/null || true)
    if [ -n "$linker_from_path" ] && [ -x "$linker_from_path" ]; then
        printf '%s\n' "$linker_from_path"
        return 0
    fi
    echo "FAIL: no RISC-V-capable ld.lld found for the Core partial link" >&2
    return 1
}

echo "Partially linking the Core modules and consumer..."
riscv_linker=$(find_riscv_linker)
json_core_object=
if [ -n "$json_core_dir" ]; then
    json_core_object=$workdir/_JSONCore.o
fi
"$riscv_linker" -r \
    -o "$workdir/embedded-wire-linked.o" \
    "$workdir/embedded-wire-link-probe.o" \
    "$workdir/AxolotyWire.o" \
    $json_core_object
wire_linked_size=$(wc -c < "$workdir/embedded-wire-linked.o")
echo "  AxolotyWire link probe: ${wire_linked_size} bytes"

"$riscv_linker" -r \
    -o "$workdir/embedded-core-linked.o" \
    "$workdir/StaticIoActorEmbeddedConsumer.o" \
    "$workdir/AxolotyStaticRuntime.o" \
    "$workdir/AxolotyCoatyModels.o" \
    "$workdir/AxolotyProtocol.o" \
    "$workdir/AxolotyObjectModel.o" \
    "$workdir/AxolotyWire.o" \
    $json_core_object

# A relocatable link intentionally has no executable entry point, libgcc, or
# libc. It must still resolve Core and consumer references among these objects.
# ld.lld accepts unresolved symbols with -r, so inspect both results and allow
# only runtime symbols that the firmware image resolves later.
check_unresolved_symbols() {
    object=$1
    if ! nm "$object" >"$workdir/linked-symbols.txt"; then
        echo "FAIL: nm could not inspect the RISC-V partial link: $object" >&2
        exit 1
    fi
    unresolved_symbols=$(awk '$1 ~ /^[UuWwVv]$/ { print $2 } $2 ~ /^[UuWwVv]$/ { print $3 }' "$workdir/linked-symbols.txt")
    unexpected_symbols=$(for symbol in $unresolved_symbols; do
        case "$symbol" in
            \$e*|_swift_*|swift_*|__swift_assignWithCopy_strong|__swift_assignWithTake_strong|__swift_destroy_strong|__swift_initWithCopy_strong|__swift_memcpy4_4|__adddf3|__ashldi3|__divdf3|__floatunsidf|__lshrdi3|__muldf3|__nedf2|__stack_chk_fail|__stack_chk_guard|__udivdi3|arc4random_buf|free|memcpy|memmove|memset|posix_memalign) ;;
            *) printf '%s\n' "$symbol" ;;
        esac
    done)
    if [ -n "$unexpected_symbols" ]; then
        echo "FAIL: partial link leaves unexpected unresolved symbols in $object:" >&2
        printf '%s\n' "$unexpected_symbols" >&2
        exit 1
    fi
}

check_unresolved_symbols "$workdir/embedded-wire-linked.o"
check_unresolved_symbols "$workdir/embedded-core-linked.o"

# Prove that the symbol check can fail: an object that calls an unknown
# function must be refused.
cat > "$workdir/unresolved-probe.swift" <<'SWIFT'
@_silgen_name("axoloty_unresolved_probe")
func axolotyUnresolvedProbe()

@_cdecl("axoloty_unresolved_anchor")
func axolotyUnresolvedAnchor() {
    axolotyUnresolvedProbe()
}
SWIFT
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -parse-as-library -Osize -wmo \
    -module-name UnresolvedProbe \
    -c "$workdir/unresolved-probe.swift" \
    -o "$workdir/unresolved-probe.o"
"$riscv_linker" -r -o "$workdir/unresolved-probe-linked.o" "$workdir/unresolved-probe.o"
if (check_unresolved_symbols "$workdir/unresolved-probe-linked.o") >"$workdir/unresolved-probe.log" 2>&1; then
    echo "FAIL: the symbol check accepts an object with an unknown symbol" >&2
    exit 1
fi
grep -Fxq 'axoloty_unresolved_probe' "$workdir/unresolved-probe.log" || {
    cat "$workdir/unresolved-probe.log" >&2
    echo "FAIL: the symbol check does not name the unknown symbol" >&2
    exit 1
}
echo "  Symbol check: an unknown symbol is refused"

linked_size=$(wc -c < "$workdir/embedded-core-linked.o")

# CBOR-only leg: compile the same portable AxolotyWire sources with no
# `_JSONCore` module in the include path, link a CBOR-only consumer, and assert
# that no JSON symbol survives. This proves `axoloty/1` works without the JSON
# parser, which is the point of the default-enabled `CoatyJSON` trait.
cbor_dir="$workdir/cbor-only"
cbor_fixture="$source_root/Tests/Support/fixtures/embedded-cbor-consumer.swift"
[ -f "$cbor_fixture" ] || {
    echo "FAIL: CBOR-only Embedded consumer fixture is missing: $cbor_fixture" >&2
    exit 1
}
mkdir -p -- "$cbor_dir"

echo "Compiling the CBOR-only Embedded consumer without _JSONCore..."
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -parse-as-library -Osize -wmo \
    -module-name AxolotyWire \
    -I "$cbor_dir" \
    -c "$AXOLOTY_WIRE_SOURCE_DIR"/*.swift "$cbor_fixture" \
    -o "$cbor_dir/EmbeddedCBORConsumer.o"

"$riscv_linker" -r \
    -o "$workdir/embedded-cbor-linked.o" \
    "$cbor_dir/EmbeddedCBORConsumer.o"

check_unresolved_symbols "$workdir/embedded-cbor-linked.o"
if nm "$workdir/embedded-cbor-linked.o" | grep -q '_JSONCore'; then
    echo "FAIL: the CBOR-only partial link still references _JSONCore" >&2
    exit 1
fi
cbor_linked_size=$(wc -c < "$workdir/embedded-cbor-linked.o")
echo "  CBOR-only consumer link: ${cbor_linked_size} bytes"

# Compile and link the complete public static-runtime path a CBOR-only firmware
# consumer selects. This leg intentionally has no `_JSONCore` module in any
# include path; compiling AxolotyWire alone does not prove that ObjectModel,
# Protocol, CoatyModels, and StaticRuntime can be consumed without JSON.
cbor_core_dir="$workdir/cbor-core-only"
mkdir -p -- "$cbor_core_dir"

cbor_core_target=riscv32-none-none-eabi
cbor_core_testing_flags=
compile_cbor_core_module() {
    module_name=$1
    module_dir=$2
    shift 2

    set --
    for source in "$module_dir"/*.swift; do
        [ -f "$source" ] || continue
        set -- "$@" "$source"
    done
    [ "$#" -gt 0 ] || {
        echo "FAIL: no Swift sources found for $module_name at $module_dir" >&2
        exit 1
    }

    echo "Compiling CBOR-only $module_name as Embedded Swift..."
    if [ "$module_name" = AxolotyStaticRuntime ]; then
        swiftc \
            -target "$cbor_core_target" \
            -swift-version 6 \
            -enable-experimental-feature Embedded \
            -enable-experimental-feature Lifetimes \
            -parse-as-library -Osize -wmo $cbor_core_testing_flags \
            -warnings-as-errors \
            -module-name "$module_name" \
            -load-plugin-executable "$macro_tool#AxolotyStaticRuntimeMacrosImplementation" \
            -I "$cbor_core_dir" \
            -emit-module -emit-module-path "$cbor_core_dir/$module_name.swiftmodule" \
            -c "$@" \
            -o "$cbor_core_dir/$module_name.o"
    else
        swiftc \
            -target "$cbor_core_target" \
            -swift-version 6 \
            -enable-experimental-feature Embedded \
            -enable-experimental-feature Lifetimes \
            -parse-as-library -Osize -wmo $cbor_core_testing_flags \
            -module-name "$module_name" \
            -I "$cbor_core_dir" \
            -emit-module -emit-module-path "$cbor_core_dir/$module_name.swiftmodule" \
            -c "$@" \
            -o "$cbor_core_dir/$module_name.o"
    fi
}

compile_cbor_core_module AxolotyWire "$AXOLOTY_WIRE_SOURCE_DIR"
compile_cbor_core_module AxolotyObjectModel "$AXOLOTY_OBJECT_MODEL_SOURCE_DIR"
compile_cbor_core_module AxolotyProtocol "$AXOLOTY_PROTOCOL_SOURCE_DIR"
compile_cbor_core_module AxolotyCoatyModels "$AXOLOTY_COATY_MODELS_SOURCE_DIR"
compile_cbor_core_module AxolotyStaticRuntime "$AXOLOTY_STATIC_RUNTIME_SOURCE_DIR"

cbor_core_fixture="$source_root/Tests/Support/fixtures/embedded-cbor-core-consumer.swift"
[ -f "$cbor_core_fixture" ] || {
    echo "FAIL: CBOR-only Core consumer fixture is missing: $cbor_core_fixture" >&2
    exit 1
}
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -parse-as-library -Osize -wmo \
    -module-name EmbeddedCBORCoreConsumer \
    -I "$cbor_core_dir" \
    -c "$cbor_core_fixture" \
    -o "$cbor_core_dir/EmbeddedCBORCoreConsumer.o"

"$riscv_linker" -r \
    -o "$workdir/embedded-cbor-core-linked.o" \
    "$cbor_core_dir/EmbeddedCBORCoreConsumer.o" \
    "$cbor_core_dir/AxolotyStaticRuntime.o" \
    "$cbor_core_dir/AxolotyCoatyModels.o" \
    "$cbor_core_dir/AxolotyProtocol.o" \
    "$cbor_core_dir/AxolotyObjectModel.o" \
    "$cbor_core_dir/AxolotyWire.o"
check_unresolved_symbols "$workdir/embedded-cbor-core-linked.o"
if nm "$workdir/embedded-cbor-core-linked.o" | grep -q '_JSONCore'; then
    echo "FAIL: the CBOR-only Core partial link still references _JSONCore" >&2
    exit 1
fi
cbor_core_linked_size=$(wc -c < "$workdir/embedded-cbor-core-linked.o")
echo "  CBOR-only Core consumer link: ${cbor_core_linked_size} bytes"

echo "Checking the stack of the static runtime entry points..."
swiftc \
    -target riscv32-none-none-eabi \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -parse-as-library -Osize -wmo \
    -module-name EmbeddedStackProbe \
    -I "$cbor_core_dir" \
    -c "$source_root/Tests/Support/fixtures/embedded-stack-probe.swift" \
    -o "$cbor_core_dir/EmbeddedStackProbe.o"
"$riscv_linker" -r \
    -o "$workdir/embedded-stack-linked.o" \
    "$cbor_core_dir/EmbeddedStackProbe.o" \
    "$cbor_core_dir/AxolotyStaticRuntime.o" \
    "$cbor_core_dir/AxolotyCoatyModels.o" \
    "$cbor_core_dir/AxolotyProtocol.o" \
    "$cbor_core_dir/AxolotyObjectModel.o" \
    "$cbor_core_dir/AxolotyWire.o"
node "$source_root/Tests/Support/checks/check-embedded-stack.mjs" "$workdir/embedded-stack-linked.o"

echo "Running Embedded Swift parser behavior probe..."
host_target=$(swiftc -print-target-info | node -e 'let data=""; process.stdin.on("data", chunk => data += chunk); process.stdin.on("end", () => process.stdout.write(JSON.parse(data).target.triple));')
swift_resource_dir=$(swiftc -print-target-info | node -e 'let data=""; process.stdin.on("data", chunk => data += chunk); process.stdin.on("end", () => process.stdout.write(JSON.parse(data).paths.runtimeResourcePath));')
unicode_archive="$swift_resource_dir/embedded/$host_target/libswiftUnicodeDataTables.a"
[ -f "$unicode_archive" ] || {
    echo "FAIL: Embedded Unicode archive not found for host target $host_target at $unicode_archive" >&2
    exit 1
}
clang -c "$host_shims" -o "$workdir/embedded-host-shims.o"

# The JSON parser probe only runs when the contract selects a JSON profile.
if [ -n "$json_core_dir" ]; then
    set --
    for source in "$json_core_dir"/*.swift "$json_core_dir"/Parser/*.swift "$json_core_dir"/SIMD/*.swift; do
        [ -f "$source" ] || continue
        set -- "$@" "$source"
    done
    [ "$#" -gt 0 ] || {
        echo "FAIL: no _JSONCore source files found for the host parser probe" >&2
        exit 1
    }

    swiftc \
        -target "$host_target" \
        -swift-version 6 \
        -enable-experimental-feature Embedded \
        -enable-experimental-feature Lifetimes \
        -enable-experimental-feature StrictConcurrency \
        -package-name IkigaJSON \
        -parse-as-library -Osize -wmo \
        -module-name _JSONCore \
        -emit-module -c "$@" \
        -o "$workdir/JSONCore-host.o" \
        -emit-module-path "$workdir/_JSONCore.swiftmodule"
    swiftc \
        -target "$host_target" \
        -swift-version 6 \
        -enable-experimental-feature Embedded \
        -enable-experimental-feature Lifetimes \
        -enable-experimental-feature StrictConcurrency \
        -Osize -wmo \
        -I "$workdir" \
        "$AXOLOTY_WIRE_SOURCE_DIR"/*.swift "$parser_probe" \
        "$workdir/JSONCore-host.o" \
        "$workdir/embedded-host-shims.o" \
        "$unicode_archive" \
        -Xlinker -lm \
        -o "$workdir/embedded-parser-probe"
    "$workdir/embedded-parser-probe"

    echo "  Parser behavior: valid, missing-data, literal, number, and nesting mappings passed"
fi

echo "Running the CBOR-only Embedded consumer on the host..."
swiftc \
    -target "$host_target" \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -enable-experimental-feature StrictConcurrency \
    -Osize -wmo \
    -I "$cbor_dir" \
    "$AXOLOTY_WIRE_SOURCE_DIR"/*.swift "$cbor_fixture" \
    "$workdir/embedded-host-shims.o" \
    "$unicode_archive" \
    -Xlinker -lm \
    -o "$workdir/embedded-cbor-consumer"
"$workdir/embedded-cbor-consumer"

echo "  CBOR behavior: axoloty/1 encode and decode passed without _JSONCore"
# Run the exact full-Core consumer fixture with the Embedded compiler mode on
# the host, using a separate include directory with no JSON parser module.
# RISC-V objects cannot execute on this host; no emulator or hardware runner
# belongs to this gate.
echo "Running the CBOR-only Core Embedded consumer on the host..."
cbor_core_dir="$workdir/cbor-core-host"
cbor_core_target=$host_target
cbor_core_testing_flags=-enable-testing
mkdir -p -- "$cbor_core_dir"
compile_cbor_core_module AxolotyWire "$AXOLOTY_WIRE_SOURCE_DIR"
compile_cbor_core_module AxolotyObjectModel "$AXOLOTY_OBJECT_MODEL_SOURCE_DIR"
compile_cbor_core_module AxolotyProtocol "$AXOLOTY_PROTOCOL_SOURCE_DIR"
compile_cbor_core_module AxolotyCoatyModels "$AXOLOTY_COATY_MODELS_SOURCE_DIR"
compile_cbor_core_module AxolotyStaticRuntime "$AXOLOTY_STATIC_RUNTIME_SOURCE_DIR"
swiftc \
    -target "$host_target" \
    -swift-version 6 \
    -enable-experimental-feature Embedded \
    -enable-experimental-feature Lifetimes \
    -parse-as-library -Osize -wmo \
    -D CBOR_CORE_INTERNAL_TESTS \
    -I "$cbor_core_dir" \
    "$cbor_core_fixture" \
    "$cbor_core_dir"/*.o \
    "$workdir/embedded-host-shims.o" \
    "$unicode_archive" \
    -Xlinker -lm \
    -o "$workdir/embedded-cbor-core-consumer"
if nm "$workdir/embedded-cbor-core-consumer" | grep -q '_JSONCore'; then
    echo "FAIL: the CBOR-only Core host executable references _JSONCore" >&2
    exit 1
fi
echo "  CBOR-only Core host executable built without _JSONCore; executing..."
"$workdir/embedded-cbor-core-consumer"
echo "  CBOR Core behavior: bounded objects, StaticRuntime, and JSON-only typed failures passed without _JSONCore"
# Prove that a failed precondition stops this executable. The trap is SIGILL on
# x86-64 and SIGTRAP on arm64.
trap_status=0
(
    ulimit -c 0
    AXOLOTY_HOST_PROBE_TRAP=1 "$workdir/embedded-cbor-core-consumer" || exit "$?"
) >"$workdir/trap-probe.log" 2>&1 || trap_status=$?
case "$trap_status" in
    132|133) echo "  CBOR Core trap: a failed precondition stops the executable" ;;
    *)
        cat "$workdir/trap-probe.log" >&2
        echo "FAIL: expected a trap in the CBOR Core executable, got exit status $trap_status" >&2
        exit 1
        ;;
esac

# Probe each absent public predicate contract independently. A missing import
# or unrelated diagnostic cannot satisfy the expected missing-type failure.
for absent_type in 'ObjectPredicate<4, 4, 4, 64>' ObjectPredicateOperator ObjectPredicateLiteral ObjectPredicateExpression PredicateOperator PredicateLiteral PredicateExpression CoatyFilterAdapter; do
    cat > "$workdir/absent-api.swift" <<SWIFT
import AxolotyObjectModel
import AxolotyProtocol
func absentAPI(_ value: $absent_type) {}
SWIFT
    if swiftc -target "$host_target" -swift-version 6 \
        -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes \
        -parse-as-library -wmo -typecheck -I "$cbor_core_dir" \
        "$workdir/absent-api.swift" >"$workdir/absent-api.log" 2>&1; then
        echo "FAIL: CBOR-only build exposes $absent_type" >&2
        exit 1
    fi
    missing_name=${absent_type%%<*}
    if ! grep -Fq "cannot find type '$missing_name' in scope" "$workdir/absent-api.log"; then
        cat "$workdir/absent-api.log" >&2
        echo "FAIL: absence probe failed for an unexpected reason: $absent_type" >&2
        exit 1
    fi
    echo "  CBOR-only absence: $missing_name"
done
# The JSON initializer of WireReader is absent, although the type is present.
# The RISC-V link probe above calls the same initializer in the JSON build. Only
# line 3, the call, may fail here.
cat > "$workdir/absent-json-reader.swift" <<'SWIFT'
import AxolotyWire
func jsonReaderLength(_ reader: WireReader, _ bytes: UnsafePointer<UInt8>, _ length: Int) -> Int {
    WireReader(bytes: bytes, length: length).length
}
SWIFT
if swiftc -target "$host_target" -swift-version 6 \
    -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes \
    -parse-as-library -wmo -typecheck -I "$cbor_core_dir" \
    "$workdir/absent-json-reader.swift" >"$workdir/absent-json-reader.log" 2>&1; then
    echo "FAIL: CBOR-only build exposes the JSON initializer of WireReader" >&2
    exit 1
fi
if ! grep -q 'absent-json-reader\.swift:3:[0-9]*: error: ' "$workdir/absent-json-reader.log" ||
    grep -F ': error: ' "$workdir/absent-json-reader.log" | grep -Fvq 'absent-json-reader.swift:3:'; then
    cat "$workdir/absent-json-reader.log" >&2
    echo "FAIL: JSON initializer probe failed for an unexpected reason" >&2
    exit 1
fi
echo "  CBOR-only absence: JSON initializer of WireReader"
# The matcher is internal even in JSON builds. @testable import makes its
# absence observable instead of mistaking access control for a missing API.
cat > "$workdir/absent-matcher.swift" <<'SWIFT'
@testable import AxolotyObjectModel
let matcher = ObjectPredicateMatcher.self
SWIFT
if swiftc -target "$host_target" -swift-version 6 \
    -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes \
    -parse-as-library -wmo -typecheck -I "$cbor_core_dir" \
    "$workdir/absent-matcher.swift" >"$workdir/absent-matcher.log" 2>&1; then
    echo "FAIL: CBOR-only build exposes ObjectPredicateMatcher" >&2
    exit 1
fi
grep -Fq "cannot find 'ObjectPredicateMatcher' in scope" "$workdir/absent-matcher.log" || {
    cat "$workdir/absent-matcher.log" >&2
    exit 1
}
echo "  CBOR-only absence: ObjectPredicateMatcher"

if [ -n "$json_core_dir" ]; then
    echo "EMBEDDED SWIFT CORE OK — five portable modules, StaticIoActor consumer, RISC-V link probe, CBOR-only Wire and Core consumers, and parser probe passed: ${linked_size} bytes, ${cbor_core_linked_size} bytes"
else
    echo "EMBEDDED SWIFT CORE OK — five portable modules, StaticIoActor consumer, CBOR-only Wire and Core consumers passed without _JSONCore: ${cbor_linked_size} bytes, ${cbor_core_linked_size} bytes"
fi
