// AIの端末をherdr coreで動かし、Herdr.appでも開けるようにするTODDのプラグイン。
import Foundation

do {
    let input = try FileHandle.standardInput.readToEnd() ?? Data()
    FileHandle.standardOutput.write(try HcPlugin(environment: ProcessInfo.processInfo.environment).respond(to: input))
} catch {
    FileHandle.standardError.write(Data(((error as? Failure)?.message ?? "\(error)").utf8))
    exit(1)
}
