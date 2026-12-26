import Foundation
import WebKit
import UniformTypeIdentifiers

/// Sirve rutas del pack cifrado (g.dat), binarios Test Song (tsbin/) y carpetas SAF como gcd://app/...
/// Soporta HTTP Range (206 Partial Content) y cancelación segura de tareas (evita crashes en WKURLSchemeTask).
final class AssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private let lock = NSLock()
    private var stoppedTasks = Set<ObjectIdentifier>()
    private let workQueue = DispatchQueue(label: "com.gamercb.gcd.scheme", qos: .userInitiated, attributes: .concurrent)

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskId = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url else {
            deliverError(urlSchemeTask, taskId: taskId, error: PackCrypto.PackError.missing("url"))
            return
        }

        let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        var path = url.path
        while path.hasPrefix("/") { path = String(path.dropFirst()) }
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        if let h = path.firstIndex(of: "#") { path = String(path[..<h]) }
        path = path.removingPercentEncoding ?? path

        workQueue.async { [weak self] in
            guard let self, !self.isStopped(taskId) else { return }

            // 1. Archivos de carpeta elegida con UIDocumentPicker (/__gcd_saf/<token>/<index>)
            if path.hasPrefix("__gcd_saf/") {
                let parts = path.split(separator: "/", omittingEmptySubsequences: true)
                if parts.count == 3, let idx = Int(parts[2]),
                   let fileURL = SAFFolderStore.shared.fileURL(token: String(parts[1]), index: idx) {
                    self.serveFileURL(fileURL, url: url, rangeHeader: rangeHeader, task: urlSchemeTask, taskId: taskId)
                    return
                }
                self.deliverNotFound(url: url, task: urlSchemeTask, taskId: taskId)
                return
            }

            // 2. Binarios pesados de Test Song (tsbin/) servidos directo desde disco (bajo uso de RAM)
            if path.hasPrefix("testsong/") {
                let rel = String(path.dropFirst(9))
                if let fileURL = PackCrypto.tsBinURL(for: rel) {
                    self.serveFileURL(fileURL, url: url, rangeHeader: rangeHeader, task: urlSchemeTask, taskId: taskId)
                    return
                }
            }

            // 3. Pack cifrado GCDP2 (g.dat)
            do {
                let data = try PackCrypto.openPath(path)
                guard !self.isStopped(taskId) else { return }
                self.serveData(data, path: path, url: url, rangeHeader: rangeHeader, task: urlSchemeTask, taskId: taskId)
            } catch PackCrypto.PackError.missing {
                self.deliverNotFound(url: url, task: urlSchemeTask, taskId: taskId)
            } catch {
                NSLog("[GCD] asset error %@: %@", path, String(describing: error))
                self.deliverError(urlSchemeTask, taskId: taskId, error: error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskId = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        stoppedTasks.insert(taskId)
        lock.unlock()
    }

    private func isStopped(_ taskId: ObjectIdentifier) -> Bool {
        lock.lock()
        let stopped = stoppedTasks.contains(taskId)
        lock.unlock()
        return stopped
    }

    private func clearStopped(_ taskId: ObjectIdentifier) {
        lock.lock()
        stoppedTasks.remove(taskId)
        lock.unlock()
    }

    private func serveFileURL(_ fileURL: URL, url: URL, rangeHeader: String?, task: WKURLSchemeTask, taskId: ObjectIdentifier) {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let total = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let mime = Self.mime(for: fileURL.path)

            if let rangeHeader, let range = Self.parseRange(rangeHeader, total: total) {
                switch range {
                case .valid(let start, let end):
                    let len = end - start + 1
                    let fh = try FileHandle(forReadingFrom: fileURL)
                    defer { try? fh.close() }
                    try fh.seek(toOffset: UInt64(start))
                    let chunk = (try fh.read(upToCount: len)) ?? Data()
                    deliverResponse(url: url, statusCode: 206, mime: mime, data: chunk,
                                    contentRange: "bytes \(start)-\(end)/\(total)", task: task, taskId: taskId)
                    return
                case .invalid:
                    deliverRangeNotSatisfiable(url: url, total: total, task: task, taskId: taskId)
                    return
                }
            }

            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            deliverResponse(url: url, statusCode: 200, mime: mime, data: data, contentRange: nil, task: task, taskId: taskId)
        } catch {
            NSLog("[GCD] file read error %@: %@", fileURL.lastPathComponent, String(describing: error))
            deliverNotFound(url: url, task: task, taskId: taskId)
        }
    }

    private func serveData(_ data: Data, path: String, url: URL, rangeHeader: String?, task: WKURLSchemeTask, taskId: ObjectIdentifier) {
        let mime = Self.mime(for: path)
        let total = data.count

        if let rangeHeader, let range = Self.parseRange(rangeHeader, total: total) {
            switch range {
            case .valid(let start, let end):
                let chunk = data.subdata(in: start..<(end + 1))
                deliverResponse(url: url, statusCode: 206, mime: mime, data: chunk,
                                contentRange: "bytes \(start)-\(end)/\(total)", task: task, taskId: taskId)
                return
            case .invalid:
                deliverRangeNotSatisfiable(url: url, total: total, task: task, taskId: taskId)
                return
            }
        }

        deliverResponse(url: url, statusCode: 200, mime: mime, data: data, contentRange: nil, task: task, taskId: taskId)
    }

    private func deliverResponse(url: URL, statusCode: Int, mime: String, data: Data,
                                 contentRange: String?, task: WKURLSchemeTask, taskId: ObjectIdentifier) {
        var ct = mime
        if mime.hasPrefix("text/") || mime == "application/json" || mime == "application/xml" || mime == "image/svg+xml" {
            ct += "; charset=utf-8"
        }
        var headers: [String: String] = [
            "Content-Type": ct,
            "Content-Length": String(data.count),
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache"
        ]
        if let contentRange { headers["Content-Range"] = contentRange }

        let resp: URLResponse = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didReceive(resp)
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didReceive(data)
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didFinish()
        }
    }

    private func deliverNotFound(url: URL, task: WKURLSchemeTask, taskId: ObjectIdentifier) {
        let body = Data("Not Found".utf8)
        let headers = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": String(body.count),
            "Access-Control-Allow-Origin": "*"
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: "text/plain", expectedContentLength: body.count, textEncodingName: "utf-8")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didReceive(resp)
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didReceive(body)
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didFinish()
        }
    }

    private func deliverRangeNotSatisfiable(url: URL, total: Int, task: WKURLSchemeTask, taskId: ObjectIdentifier) {
        let headers = [
            "Content-Range": "bytes */\(total)",
            "Content-Length": "0",
            "Access-Control-Allow-Origin": "*"
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didReceive(resp)
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didFinish()
        }
    }

    private func deliverError(_ task: WKURLSchemeTask, taskId: ObjectIdentifier, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isStopped(taskId) { self.clearStopped(taskId); return }
            task.didFailWithError(error)
        }
    }

    private enum RangeParseResult {
        case valid(Int, Int)
        case invalid
    }

    private static func parseRange(_ header: String, total: Int) -> RangeParseResult? {
        guard total > 0 else { return .invalid }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .invalid }

        let sStr = parts[0].trimmingCharacters(in: .whitespaces)
        let eStr = parts[1].trimmingCharacters(in: .whitespaces)

        if sStr.isEmpty {
            guard let suffix = Int(eStr), suffix > 0 else { return .invalid }
            let start = max(0, total - suffix)
            return .valid(start, total - 1)
        }
        guard let start = Int(sStr), start >= 0, start < total else { return .invalid }
        if eStr.isEmpty {
            return .valid(start, total - 1)
        }
        guard let rawEnd = Int(eStr), rawEnd >= start else { return .invalid }
        return .valid(start, min(rawEnd, total - 1))
    }

    static func mime(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "fnfc", "zip": return "application/zip"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp3": return "audio/mpeg"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "wasm": return "application/wasm"
        case "xml": return "application/xml"
        case "txt", "glsl", "frag", "vert", "hxc", "hx", "lua": return "text/plain"
        default:
            if let ut = UTType(filenameExtension: ext), let m = ut.preferredMIMEType { return m }
            return "application/octet-stream"
        }
    }
}
