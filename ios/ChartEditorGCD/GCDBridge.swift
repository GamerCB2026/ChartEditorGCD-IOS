import Foundation
import WebKit
import UIKit
import UniformTypeIdentifiers

/// Almacén thread-safe para carpetas seleccionadas con UIDocumentPickerViewController.
final class SAFFolderStore {
    static let shared = SAFFolderStore()
    private let lock = NSLock()
    private var entries: [String: (rootURL: URL, accessed: Bool, files: [URL])] = [:]

    func register(rootURL: URL, accessed: Bool, files: [URL]) -> String {
        let token = UUID().uuidString
        lock.lock()
        entries[token] = (rootURL, accessed, files)
        lock.unlock()
        return token
    }

    func fileURL(token: String, index: Int) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard let e = entries[token], index >= 0, index < e.files.count else { return nil }
        return e.files[index]
    }

    func release(token: String) {
        lock.lock()
        let removed = entries.removeValue(forKey: token)
        lock.unlock()
        if let removed, removed.accessed {
            removed.rootURL.stopAccessingSecurityScopedResource()
        }
    }
}

final class GCDBridge: NSObject, WKScriptMessageHandler, UIDocumentPickerDelegate {
    weak var webView: WKWebView?
    weak var hostController: UIViewController?

    private let dlQueue = DispatchQueue(label: "com.gamercb.gcd.download", qos: .userInitiated)
    private var activeDownloads: [Int: (url: URL, handle: FileHandle)] = [:]
    private var pendingFolderPickId: Int?
    private weak var pendingFolderWebView: WKWebView?
    private weak var currentToastLabel: UILabel?

    static var userScript: WKUserScript {
        let js = """
        (function(){
          if (window.__gcdIosBridge) return;
          window.__gcdIosBridge = true;
          document.documentElement.classList.add('gcd-apk');

          function post(name, payload){
            try { window.webkit.messageHandlers.gcd.postMessage(Object.assign({t:name}, payload||{})); } catch(e) {}
          }

          // ---- 1. Rastrear y desbloquear TODOS los AudioContext en iOS (Chart, Camera, Test Song) ----
          var trackedCtxs = [];
          window.__gcdAudioContexts = trackedCtxs;
          function wrapAudioContext(Ctor) {
            if (!Ctor || Ctor.__gcdWrapped) return Ctor;
            var Wrapped = function(opts) {
              var ctx = opts !== undefined ? new Ctor(opts) : new Ctor();
              trackedCtxs.push(ctx);
              return ctx;
            };
            Wrapped.prototype = Ctor.prototype;
            Object.setPrototypeOf(Wrapped, Ctor);
            Wrapped.__gcdWrapped = true;
            return Wrapped;
          }
          try {
            if (window.AudioContext) window.AudioContext = wrapAudioContext(window.AudioContext);
            if (window.webkitAudioContext) window.webkitAudioContext = wrapAudioContext(window.webkitAudioContext);
          } catch (e) {}

          function unlockAllAudio() {
            for (var i = 0; i < trackedCtxs.length; i++) {
              var c = trackedCtxs[i];
              if (!c) continue;
              try {
                if (c.state !== 'running' && typeof c.resume === 'function') {
                  c.resume().catch(function(){});
                }
                if (!c.__gcdUnlocked && typeof c.createBuffer === 'function') {
                  var b = c.createBuffer(1, 1, 22050);
                  var s = c.createBufferSource();
                  s.buffer = b;
                  s.connect(c.destination);
                  s.start(0);
                  c.__gcdUnlocked = true;
                }
              } catch (e) {}
            }
          }
          window.addEventListener('touchstart', unlockAllAudio, { passive: true, capture: true });
          window.addEventListener('touchend', unlockAllAudio, { passive: true, capture: true });
          window.addEventListener('pointerdown', unlockAllAudio, { passive: true, capture: true });
          window.addEventListener('click', unlockAllAudio, { passive: true, capture: true });

          // ---- 2. Decodificador nativo .ogg (stb_vorbis arm64) transparente en decodeAudioData ----
          function abToBase64(ab) {
            var u8 = new Uint8Array(ab);
            var chunk = 0x8000;
            var parts = [];
            for (var i = 0; i < u8.length; i += chunk) {
              parts.push(String.fromCharCode.apply(null, u8.subarray(i, Math.min(i + chunk, u8.length))));
            }
            return btoa(parts.join(''));
          }
          function base64ToAb(b64) {
            var bin = atob(b64);
            var len = bin.length;
            var u8 = new Uint8Array(len);
            for (var i = 0; i < len; i++) u8[i] = bin.charCodeAt(i);
            return u8.buffer;
          }
          function isOggBytes(ab) {
            if (!ab || ab.byteLength < 4) return false;
            var u8 = new Uint8Array(ab, 0, 4);
            return u8[0] === 0x4F && u8[1] === 0x67 && u8[2] === 0x67 && u8[3] === 0x53; // "OggS"
          }
          try {
            var BaseCtx = window.BaseAudioContext || window.AudioContext || window.webkitAudioContext;
            if (BaseCtx && BaseCtx.prototype && BaseCtx.prototype.decodeAudioData && !BaseCtx.prototype.__gcdOggPatched) {
              var origDecode = BaseCtx.prototype.decodeAudioData;
              BaseCtx.prototype.__gcdOggPatched = true;
              BaseCtx.prototype.decodeAudioData = function(audioData, successCb, errorCb) {
                var self = this;
                if (isOggBytes(audioData) && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.gcdOgg) {
                  var p = Promise.resolve().then(function() {
                    var b64 = abToBase64(audioData);
                    return window.webkit.messageHandlers.gcdOgg.postMessage(b64);
                  }).then(function(wavB64) {
                    var wavAb = base64ToAb(wavB64);
                    return new Promise(function(ok, bad) {
                      var r = origDecode.call(self, wavAb, ok, bad);
                      if (r && typeof r.then === 'function') r.then(ok, bad);
                    });
                  });
                  if (typeof successCb === 'function' || typeof errorCb === 'function') {
                    p.then(function(buf) { if (successCb) successCb(buf); }, function(err) { if (errorCb) errorCb(err); });
                  }
                  return p;
                }
                return origDecode.apply(self, arguments);
              };
            }
          } catch (e) {}

          // ---- 3. API window.GCDAndroid ----
          var dlSeq = 0;
          window.GCDAndroid = {
            isAndroidApp: function(){ return true; },
            isIOSApp: function(){ return true; },
            canPickFolder: function(){ return true; },
            toast: function(msg){ post('toast', {msg: String(msg||'')}); },
            openExternalUrl: function(url){ post('open', {url: String(url||'')}); },
            lockOrientation: function(o){ post('orient', {o: String(o||'any')}); },
            beginDownload: function(name, mime){
              var id = ++dlSeq;
              post('dlStart', {id: id, name: String(name || ('archivo-' + Date.now())), mime: String(mime || '')});
              return id;
            },
            appendChunk: function(id, b64){
              if (!id || !b64) return;
              post('dlChunk', {id: Number(id), b64: String(b64)});
            },
            finishDownload: function(id){
              if (!id) return;
              post('dlFinish', {id: Number(id)});
            },
            pickFolder: function(id){
              post('pickFolder', {id: Number(id || 0)});
            },
            releaseFolder: function(token){
              if (token) post('releaseFolder', {token: String(token)});
            }
          };

          // ---- 4. Descargas blob:/data: -> Hoja de compartir / Guardar en Archivos de iOS ----
          var CHUNK = 1536 * 1024;
          function leerTrozo(blob) {
            return new Promise(function (ok, fail) {
              var fr = new FileReader();
              fr.onload = function () { var s = String(fr.result || ''); ok(s.substring(s.indexOf(',') + 1)); };
              fr.onerror = function () { fail(fr.error); };
              fr.readAsDataURL(blob);
            });
          }
          async function guardar(href, nombre) {
            try {
              var blob = await (await fetch(href)).blob();
              nombre = nombre || ('archivo-' + Date.now());
              var id = window.GCDAndroid.beginDownload(nombre, blob.type || '');
              for (var i = 0; i < blob.size; i += CHUNK) {
                window.GCDAndroid.appendChunk(id, await leerTrozo(blob.slice(i, i + CHUNK)));
              }
              window.GCDAndroid.finishDownload(id);
            } catch (e) {
              try { window.GCDAndroid.toast('No se pudo guardar: ' + (e && e.message ? e.message : e)); } catch (x) {}
            }
          }
          function esDescargaLocal(a) {
            if (!a || !a.hasAttribute || !a.hasAttribute('download')) return false;
            var h = a.getAttribute('href') || '';
            return /^(blob:|data:)/i.test(h);
          }
          var clickOriginal = HTMLAnchorElement.prototype.click;
          HTMLAnchorElement.prototype.click = function () {
            if (esDescargaLocal(this)) { guardar(this.href, this.getAttribute('download')); return; }
            return clickOriginal.apply(this, arguments);
          };
          document.addEventListener('click', function (ev) {
            var a = ev.target && ev.target.closest ? ev.target.closest('a') : null;
            if (esDescargaLocal(a)) { ev.preventDefault(); ev.stopPropagation(); guardar(a.href, a.getAttribute('download')); }
          }, true);

          // ---- 5. Selector de carpetas (<input webkitdirectory>) + inputs desconectados + accept iOS ----
          var seq = 0, pendientes = {};
          function esCarpeta(inp) {
            return !!(inp && inp.tagName === 'INPUT' && String(inp.type).toLowerCase() === 'file' &&
              (inp.webkitdirectory || inp.hasAttribute('webkitdirectory') || inp.hasAttribute('directory')));
          }
          function abrirCarpeta(inp) {
            var id = ++seq;
            pendientes[id] = inp;
            try { window.GCDAndroid.pickFolder(id); } catch (e) { delete pendientes[id]; }
          }
          function relajarAcceptIOS(inp) {
            if (!inp || inp.tagName !== 'INPUT' || String(inp.type).toLowerCase() !== 'file') return;
            var acc = inp.getAttribute('accept') || '';
            if (/\\.(ogg|fnfc|fnfs|zip|astc|ktx2?|dds|hxc|hx|lua|frag|vert|xml|txt|json)\\b|audio\\/ogg/i.test(acc)) {
              inp.removeAttribute('accept');
            }
          }
          function asegurarEnDOM(inp) {
            if (!inp || inp.isConnected || !document.body) return;
            inp.style.cssText = 'position:fixed;left:-9999px;top:-9999px;width:1px;height:1px;opacity:0;pointer-events:none;';
            document.body.appendChild(inp);
            var limpiar = function () { setTimeout(function () { try { if (inp.parentNode) inp.parentNode.removeChild(inp); } catch (e) {} }, 1500); };
            inp.addEventListener('change', limpiar, { once: true });
            setTimeout(limpiar, 60000);
          }
          var clickInput = HTMLInputElement.prototype.click;
          HTMLInputElement.prototype.click = function () {
            if (esCarpeta(this)) { abrirCarpeta(this); return; }
            if (String(this.type).toLowerCase() === 'file') {
              relajarAcceptIOS(this);
              asegurarEnDOM(this);
            }
            return clickInput.apply(this, arguments);
          };
          document.addEventListener('click', function (ev) {
            var t = ev.target;
            if (esCarpeta(t) && ev.isTrusted) { ev.preventDefault(); ev.stopImmediatePropagation(); abrirCarpeta(t); return; }
            if (t && t.tagName === 'INPUT' && String(t.type).toLowerCase() === 'file') relajarAcceptIOS(t);
          }, true);

          var aviso = null;
          function progreso(txt) {
            if (!document.body) return;
            if (!aviso) {
              aviso = document.createElement('div');
              aviso.id = 'gcd-carpeta-apk';
              aviso.setAttribute('role', 'status');
              aviso.style.cssText = 'position:fixed;left:50%;bottom:22px;transform:translateX(-50%);z-index:2147483600;background:rgba(12,10,20,.94);color:#fff;border:2px solid #8E27F5;padding:12px 18px;font:600 14px/1.35 system-ui,sans-serif;box-shadow:0 8px 30px rgba(0,0,0,.6);max-width:90vw;text-align:center;pointer-events:none';
              document.body.appendChild(aviso);
            }
            aviso.textContent = txt;
          }
          function cerrarAviso() { if (aviso) { aviso.remove(); aviso = null; } }
          function tr(s) { return typeof window.gcdT === 'function' ? window.gcdT(s) : s; }

          window.__gcdCarpetaLista = function (id, token, raiz, json) {
            var inp = pendientes[id]; delete pendientes[id];
            if (!inp || !token) return;
            var lista = [];
            try { lista = JSON.parse(json) || []; } catch (e) { lista = []; }
            if (!lista.length) {
              try { window.GCDAndroid.releaseFolder(token); } catch (e) {}
              try { window.GCDAndroid.toast(tr('La carpeta está vacía.')); } catch (e) {}
              return;
            }
            var archivos = new Array(lista.length), hechos = 0, errores = 0, sig = 0;
            progreso(tr('Leyendo carpeta') + ' «' + raiz + '»… 0 / ' + lista.length);
            function leerUno() {
              if (sig >= lista.length) return Promise.resolve();
              var i = sig++, it = lista[i], nombre = String(it.p).split('/').pop();
              return fetch('/__gcd_saf/' + encodeURIComponent(token) + '/' + i, { cache: 'no-store' })
                .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.blob(); })
                .then(function (b) {
                  var f = new File([b], nombre, { type: it.m && it.m !== 'application/octet-stream' ? it.m : (b.type || ''), lastModified: it.t || Date.now() });
                  try { Object.defineProperty(f, 'webkitRelativePath', { value: raiz + '/' + it.p, configurable: true }); } catch (e) {}
                  f._ruta = raiz + '/' + it.p;
                  archivos[i] = f;
                })
                .catch(function () { errores++; })
                .then(function () {
                  hechos++;
                  if (hechos % 10 === 0 || hechos === lista.length) progreso(tr('Leyendo carpeta') + ' «' + raiz + '»… ' + hechos + ' / ' + lista.length);
                  return leerUno();
                });
            }
            var hilos = [];
            for (var k = 0; k < Math.min(4, lista.length); k++) hilos.push(leerUno());
            Promise.all(hilos).then(function () {
              try { window.GCDAndroid.releaseFolder(token); } catch (e) {}
              cerrarAviso();
              var fl = archivos.filter(Boolean);
              fl.item = function (n) { return fl[n] || null; };
              try { Object.defineProperty(inp, 'files', { configurable: true, get: function () { return fl; } }); } catch (e) {}
              if (errores) { try { window.GCDAndroid.toast(errores + ' ' + tr('archivos no se pudieron leer')); } catch (e) {} }
              inp.dispatchEvent(new Event('input', { bubbles: true }));
              inp.dispatchEvent(new Event('change', { bubbles: true }));
            });
          };

          // ---- 6. Bloqueo de orientación ----
          try {
            if (window.screen && screen.orientation) {
              screen.orientation.lock = function (o) { window.GCDAndroid.lockOrientation(String(o || 'any')); return Promise.resolve(); };
              screen.orientation.unlock = function () { window.GCDAndroid.lockOrientation('any'); };
            }
          } catch (e) {}
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let t = body["t"] as? String else { return }
        switch t {
        case "toast":
            if let msg = body["msg"] as? String, !msg.isEmpty {
                showToast(msg)
            }
        case "open":
            if let s = body["url"] as? String, let u = URL(string: s),
               ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                DispatchQueue.main.async { UIApplication.shared.open(u) }
            }
        case "orient":
            if let o = body["o"] as? String {
                applyOrientation(o)
            }
        case "dlStart":
            if let id = body["id"] as? Int, let rawName = body["name"] as? String {
                startDownload(id: id, rawName: rawName)
            }
        case "dlChunk":
            if let id = body["id"] as? Int, let b64 = body["b64"] as? String {
                appendDownload(id: id, base64: b64)
            }
        case "dlFinish":
            if let id = body["id"] as? Int {
                finishDownload(id: id)
            }
        case "pickFolder":
            if let id = body["id"] as? Int {
                pickFolder(id: id, from: message.webView)
            }
        case "releaseFolder":
            if let token = body["token"] as? String {
                SAFFolderStore.shared.release(token: token)
            }
        default:
            break
        }
    }

    // MARK: - Floating non-blocking Toast

    func showToast(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let container = self.hostController?.view ?? self.webView?.window else { return }
            self.currentToastLabel?.removeFromSuperview()

            let label = UILabel()
            label.text = "  \(message)  "
            label.textColor = .white
            label.font = .systemFont(ofSize: 13.5, weight: .semibold)
            label.textAlignment = .center
            label.numberOfLines = 3
            label.backgroundColor = UIColor(red: 0.08, green: 0.06, blue: 0.14, alpha: 0.92)
            label.layer.cornerRadius = 10
            label.layer.borderWidth = 1.2
            label.layer.borderColor = UIColor(red: 0.56, green: 0.15, blue: 0.96, alpha: 0.9).cgColor
            label.clipsToBounds = true
            label.translatesAutoresizingMaskIntoConstraints = false
            label.alpha = 0

            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -20),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 20),
                label.trailingAnchor.constraint(lessThanOrEqualTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -20),
                label.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
            ])
            self.currentToastLabel = label

            UIView.animate(withDuration: 0.18) { label.alpha = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                UIView.animate(withDuration: 0.25, animations: { label.alpha = 0 }) { _ in
                    label.removeFromSuperview()
                }
            }
        }
    }

    // MARK: - Orientation Lock

    private func applyOrientation(_ o: String) {
        let low = o.lowercased()
        let mask: UIInterfaceOrientationMask
        if low.contains("landscape") {
            mask = .landscape
        } else if low.contains("portrait") {
            mask = .portrait
        } else {
            mask = .all
        }
        DispatchQueue.main.async { [weak self] in
            AppDelegate.orientationMask = mask
            guard let vc = self?.hostController else { return }
            if #available(iOS 16.0, *) {
                vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                if let scene = vc.view.window?.windowScene {
                    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
                    scene.requestGeometryUpdate(prefs) { _ in }
                }
            } else {
                UIViewController.attemptRotationToDeviceOrientation()
            }
        }
    }

    // MARK: - Chunked File Downloads -> iOS Share Sheet

    private func sanitizeFilename(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "SliceGCD-export" : cleaned
    }

    private func startDownload(id: Int, rawName: String) {
        let safeName = sanitizeFilename(rawName)
        dlQueue.async { [weak self] in
            guard let self else { return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gcd-exports", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(safeName)
            try? FileManager.default.removeItem(at: url)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if let fh = try? FileHandle(forWritingTo: url) {
                self.activeDownloads[id] = (url, fh)
            } else {
                self.showToast("No se pudo crear el archivo temporal")
            }
        }
    }

    private func appendDownload(id: Int, base64: String) {
        dlQueue.async { [weak self] in
            guard let self, let entry = self.activeDownloads[id] else { return }
            if let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) {
                do {
                    try entry.handle.write(contentsOf: data)
                } catch {
                    NSLog("[GCD] download write error: %@", String(describing: error))
                }
            }
        }
    }

    private func finishDownload(id: Int) {
        dlQueue.async { [weak self] in
            guard let self, let entry = self.activeDownloads.removeValue(forKey: id) else { return }
            try? entry.handle.close()
            let fileURL = entry.url
            DispatchQueue.main.async { [weak self] in
                guard let self, let presenter = self.topPresenter() else { return }
                let sheet = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
                if let pop = sheet.popoverPresentationController {
                    pop.sourceView = presenter.view
                    pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                    pop.permittedArrowDirections = []
                }
                sheet.completionWithItemsHandler = { _, _, _, _ in
                    try? FileManager.default.removeItem(at: fileURL)
                }
                presenter.present(sheet, animated: true)
            }
        }
    }

    // MARK: - Folder Picker (UIDocumentPickerViewController) con resolución de symlinks /private/var

    private func pickFolder(id: Int, from wv: WKWebView?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let presenter = self.topPresenter() else { return }
            self.pendingFolderPickId = id
            self.pendingFolderWebView = wv ?? self.webView
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            picker.delegate = self
            picker.allowsMultipleSelection = false
            presenter.present(picker, animated: true)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pendingFolderPickId = nil
        pendingFolderWebView = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let id = pendingFolderPickId, let targetWV = pendingFolderWebView, let rootURL = urls.first else {
            pendingFolderPickId = nil
            pendingFolderWebView = nil
            return
        }
        pendingFolderPickId = nil
        pendingFolderWebView = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let accessed = rootURL.startAccessingSecurityScopedResource()
            var files: [URL] = []
            var meta: [[String: Any]] = []
            let fm = FileManager.default
            let rootResolved = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            let rootRaw = rootURL.standardizedFileURL.path
            let rootName = rootURL.lastPathComponent

            if let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                                              options: [.skipsHiddenFiles]) {
                for case let itemURL as URL in enumerator {
                    let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                    guard vals?.isRegularFile == true else { continue }
                    let fullResolved = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                    let fullRaw = itemURL.standardizedFileURL.path
                    var rel: String
                    if fullResolved.hasPrefix(rootResolved) {
                        rel = String(fullResolved.dropFirst(rootResolved.count))
                    } else if fullRaw.hasPrefix(rootRaw) {
                        rel = String(fullRaw.dropFirst(rootRaw.count))
                    } else {
                        rel = itemURL.lastPathComponent
                    }
                    while rel.hasPrefix("/") { rel = String(rel.dropFirst()) }
                    if rel.isEmpty { rel = itemURL.lastPathComponent }

                    let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970) * 1000.0)
                    files.append(itemURL)
                    meta.append([
                        "p": rel,
                        "m": AssetSchemeHandler.mime(for: rel),
                        "t": mtime
                    ])
                }
            }

            let token = SAFFolderStore.shared.register(rootURL: rootURL, accessed: accessed, files: files)
            let jsonData = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data("[]".utf8)
            let jsonStr = String(data: jsonData, encoding: .utf8) ?? "[]"

            let tokJS = Self.jsString(token)
            let rootJS = Self.jsString(rootName)
            let jsonJS = Self.jsString(jsonStr)
            let call = "window.__gcdCarpetaLista && window.__gcdCarpetaLista(\(id), \(tokJS), \(rootJS), \(jsonJS));"

            DispatchQueue.main.async {
                targetWV.evaluateJavaScript(call, completionHandler: nil)
            }
        }
    }

    private static func jsString(_ s: String) -> String {
        if let d = try? JSONSerialization.data(withJSONObject: [s]),
           let arr = String(data: d, encoding: .utf8), arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func topPresenter() -> UIViewController? {
        var vc = hostController ?? webView?.window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}
