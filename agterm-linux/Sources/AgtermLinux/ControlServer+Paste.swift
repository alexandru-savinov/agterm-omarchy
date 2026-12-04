import Foundation
import agtermCore

extension ControlServer {
    /// The worker waits for submission to the engine while GTK services the clipboard. The default
    /// deadline leaves room for the origin copy's SSH budget of up to 120 seconds for a 100 MiB bundle.
    func performPasteRequest(_ request: ControlRequest, deadline: DispatchTime = .now() + 150) -> ControlResponse {
        let box = LinuxRemoteCompanionBox(), ready = DispatchSemaphore(value: 0)
        runOnMain { MainActor.assumeIsolated {
            let finish: @MainActor (ControlResponse) -> Void = { response in box.response = response; ready.signal() }
            switch Self.route(for: request) {
            case .failure(let reason): finish(ControlResponse(ok: false, error: reason))
            case .controller(nil): finish(ControlResponse(ok: false, error: "no controller"))
            case .controller(let controller?):
                let pane = request.args?.pane.flatMap(StatusPane.init(controlName:))
                if let raw = request.args?.pane, pane == nil {
                    return finish(controller.err("invalid pane: \(raw)"))
                }
                switch controller.pasteSurface(request.target, pane: pane) {
                case .failure(let response): finish(response)
                case .success(let surface):
                    surface.pasteClipboard(deadline: deadline) { reason in
                        finish(reason.map(controller.err) ?? controller.ok(surface.sessionID))
                    }
                }
            }
        } }
        guard ready.wait(timeout: deadline) == .success else {
            return ControlResponse(ok: false, error: LinuxPasteTransfer.timeoutReason)
        }
        return box.response
    }
}

@MainActor
extension AppController {
    enum PasteSurface {
        case success(GhosttySurface)
        case failure(ControlResponse)
    }
    func pasteSurface(_ target: String?, pane: StatusPane?) -> PasteSurface {
        switch resolveSessionResponse(target) {
        case .failure(let response): return .failure(response)
        case .success(let id):
            let surface: GhosttySurface? = switch pane {
            case nil: focusedSurface(for: id)
            case .left: surfaces[id]
            case .right: splitSurfaces[id]
            case .scratch: scratchSurfaces[id]
            }
            guard let surface, surface.isRealized else { return .failure(err("session not realized")) }
            return .success(surface)
        }
    }

    /// `session.paste.text`: `text` goes in as a paste, framed for a program that asked for bracketed paste. An absent
    /// pane is the primary, as `session.type` addresses it, not the focused pane a clipboard paste follows.
    func pasteSessionTextSync(_ target: String?, pane: StatusPane?, paneID: String?, text: String) -> ControlResponse {
        switch resolveSessionResponse(target) {
        case .failure(let response): return response
        case .success(let id):
            guard let session = store.session(withID: id) else { return err("session not found") }
            let addressed: StatusPane?
            switch session.paneAddress(token: paneID, pane: pane) {
            case .unknownToken(let token): return err("unknown pane id: \(token)")
            case .pane(let value): addressed = value
            }
            let surface: GhosttySurface?
            switch addressed {
            case nil, .left: surface = surfaces[id]
            case .right:
                guard let split = splitSurfaces[id] else {
                    return err(session.hasSplit ? "session not realized" : "session has no split pane")
                }
                surface = split
            case .scratch: surface = scratchSurfaces[id]
            }
            guard let surface, surface.isRealized else { return err("session not realized") }
            if let refusal = coveredPaneRefusal(surface) { return refusal }
            if let refusal = surface.pasteRefusal { return err(refusal) }
            surface.pasteThroughProtection(text: text)
            return ok(id)
        }
    }
}
