// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Testing

@Suite
struct ParserWorkspaceTests {
    @Test
    func inlineAndHostWorkspacesUseTheSameReaderAlgorithm() {
        let payload = Array(#"{"ok":true,"value":7}"#.utf8)
        var inline = EmbeddedWireParserWorkspace()
        var host = HostWireParserWorkspace(capacity: 4096)

        payload.withUnsafeBufferPointer { buffer in
            let inlineReader = WireReader(bytes: buffer.baseAddress!, length: buffer.count, workspace: &inline)
            let hostReader = WireReader(bytes: buffer.baseAddress!, length: buffer.count, workspace: &host)
            #expect(inlineReader.readBool("ok") == true)
            #expect(hostReader.readBool("ok") == true)
            #expect(inlineReader.readInt("value") == hostReader.readInt("value"))
        }
    }

    /// Exercise the legacy workspace layout after a one-byte prefix.
    struct MisalignedContainer: ~Copyable {
        var prefix: UInt8
        var workspace: EmbeddedWireParserWorkspace
    }

    /// Preserve the legacy alignment guarantee at an odd container offset.
    @Test
    func inlineWorkspaceIsOctetAlignedAtAnOddAddress() {
        var container = MisalignedContainer(prefix: 0, workspace: EmbeddedWireParserWorkspace())
        let offset = container.workspace.withStorage { buffer in
            Int(bitPattern: buffer.baseAddress!) % MemoryLayout<UInt64>.alignment
        }
        #expect(offset == 0)
    }

    /// A long string enters the tokenizer's eight-byte scan path. Reading it
    /// through a workspace at an odd container offset must not trap.
    @Test
    func inlineWorkspaceTokenizesALongStringAtAnOddAddress() {
        var container = MisalignedContainer(prefix: 0, workspace: EmbeddedWireParserWorkspace())
        let name = String(repeating: "a", count: 300)
        let payload = Array("{\"name\":\"\(name)\"}".utf8)
        payload.withUnsafeBufferPointer { buffer in
            let reader = WireReader(
                bytes: buffer.baseAddress!, length: buffer.count, workspace: &container.workspace
            )
            #expect(reader.readString("name")?.length == 300)
        }
    }

    @Test
    func undersizedWorkspaceFailsWithoutChangingPayloadLimit() {
        let payload = Array(#"{"ok":true}"#.utf8)
        var workspace = InlineWireParserWorkspace<31>()
        payload.withUnsafeBufferPointer { buffer in
            let reader = WireReader(
                bytes: buffer.baseAddress!, length: buffer.count, workspace: &workspace
            )

            do throws(WireDecodeError) {
                try reader.validate()
                Issue.record("Expected the undersized workspace to be rejected")
            } catch {
                guard case .workspaceExceedsLimit = error.reason else {
                    Issue.record(error)
                    return
                }
            }
        }
    }
}
