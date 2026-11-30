import Foundation

extension ExtensionComplementScript {
    /// `tabs.sendMessage` and `tabs.connect` reach the tab's user scripts too
    /// (`ExtensionUserScriptMessages+Tabs`), as in Chrome; WebKit's own
    /// reach its content scripts. Inside the user scripts' part.
    static let userScriptTabsPart = #"""
            // Where the tab is, for Ombre: WebKit's numbers aren't Ombre's.
            const tabLocation = tabId => Promise.resolve(root.tabs.get(tabId)).then(tab => {
                if (!tab) throw new Error("No tab with id: " + tabId + ".");
                const location = { index: tab.index, url: tab.url || "" };
                if (!root.windows || typeof root.windows.getAll !== "function") return location;
                return Promise.resolve(root.windows.getAll()).then(list => {
                    const position = (list || []).findIndex(window => window.id === tab.windowId);
                    if (position >= 0) location.windowPosition = position;
                    return location;
                }, () => location);
            });
            // Chrome's callback form: the error in `runtime.lastError`
            // while the callback runs, as WebKit's own call does.
            const portID = () => typeof crypto === "object" && typeof crypto.randomUUID === "function"
                ? crypto.randomUUID()
                : Array.from({ length: 4 }, () => Math.random().toString(36).slice(2, 10)).join("-");
            for (const namespace of new Set([globalThis.browser, globalThis.chrome])) {
                const tabs = namespace && namespace.tabs;
                if (!tabs || typeof tabs.sendMessage !== "function" || tabs.sendMessage.__ombreUserScripts) continue;
                const nativeSend = tabs.sendMessage.bind(tabs);
                const nativeConnect = typeof tabs.connect === "function" ? tabs.connect.bind(tabs) : null;
                // The first answer wins, the user scripts' or the content
                // scripts'; no answer: nothing; no receiver at all: WebKit's error.
                const sendMessage = (tabId, message, options, callback) => {
                    if (typeof options === "function") { callback = options; options = undefined; }
                    const settings = options && typeof options === "object" ? options : {};
                    const toScripts = tabLocation(tabId).then(location => call("userScripts", "tabMessage",
                        Object.assign(location, { message: message === undefined ? null : message,
                            frameId: settings.frameId === undefined ? null : settings.frameId })))
                        .catch(() => ({ received: false }));
                    const toContent = Promise.resolve().then(() => nativeSend(tabId, message, settings))
                        .then(value => ({ ok: true, value: value }), error => ({ ok: false, error: error }));
                    const result = new Promise((resolve, reject) => {
                        let scripts = null, native = null;
                        const decide = () => {
                            if (scripts && scripts.responded) return resolve(scripts.value);
                            if (native && native.ok && native.value !== undefined) return resolve(native.value);
                            if (!scripts || !native) return;
                            if (native.ok) return resolve(native.value);
                            if (scripts.received) return resolve(undefined);
                            reject(native.error);
                        };
                        toScripts.then(value => { scripts = value || { received: false }; decide(); });
                        toContent.then(value => { native = value; decide(); });
                    });
                    if (typeof callback !== "function") return result;
                    // Chrome's callback form: an error in `runtime.lastError`,
                    // which only WebKit sets: its own call again, which nobody
                    // received the first time (no receiver gets it twice).
                    result.then(value => callback(value), () => {
                        try { nativeSend(tabId, message, settings, value => callback(value)); }
                        catch (e) { callback(undefined); }
                    });
                    return undefined;
                };
                // One port to both: WebKit's content scripts and Ombre's user
                // scripts; it ends when both did (the worker only: Ombre
                // reaches it through its channel).
                const connect = (tabId, info) => {
                    const native = nativeConnect ? nativeConnect(tabId, info) : null;
                    if (!isWorker) return native;
                    listen();
                    const id = portID();
                    const portOnMessage = event(), portOnDisconnect = event();
                    let nativeOpen = !!native, ours = "pending", closed = false;
                    const queue = [];
                    const end = () => {
                        if (closed || nativeOpen || ours !== "closed") return;
                        closed = true;
                        ports.delete(id);
                        portOnDisconnect.dispatch(composite);
                    };
                    const toOurs = item => { if (port) port.postMessage(item); };
                    const composite = {
                        name: info && info.name !== undefined ? String(info.name) : "",
                        sender: undefined,
                        onMessage: portOnMessage,
                        onDisconnect: portOnDisconnect,
                        postMessage: message => {
                            if (closed) throw new Error("Attempting to use a disconnected port object");
                            const value = message === undefined ? null : message;
                            if (nativeOpen) { try { native.postMessage(value); } catch (e) {} }
                            if (ours === "open") toOurs({ kind: "portMessage", port: id, message: value });
                            else if (ours === "pending") queue.push(value);
                        },
                        disconnect: () => {
                            if (closed) return;
                            closed = true;
                            ports.delete(id);
                            if (nativeOpen) { nativeOpen = false; try { native.disconnect(); } catch (e) {} }
                            if (ours === "open") toOurs({ kind: "portDisconnect", port: id });
                            ours = "closed";
                        }
                    };
                    if (native) {
                        native.onMessage.addListener(message => portOnMessage.dispatch(message, composite));
                        native.onDisconnect.addListener(() => { nativeOpen = false; end(); });
                    }
                    ports.set(id, { port: composite,
                        onMessage: { dispatch: message => portOnMessage.dispatch(message, composite) },
                        onDisconnect: { dispatch: () => { ours = "closed"; end(); } } });
                    tabLocation(tabId).then(location => call("userScripts", "tabConnect", Object.assign(location,
                        { port: id, name: composite.name,
                          frameId: info && info.frameId !== undefined ? info.frameId : null })))
                        .then(answer => answer && answer.connected === true, () => false)
                        .then(connected => {
                            if (closed) {
                                if (connected) toOurs({ kind: "portDisconnect", port: id });
                                return;
                            }
                            ours = connected ? "open" : "closed";
                            if (connected) {
                                for (const message of queue.splice(0)) {
                                    toOurs({ kind: "portMessage", port: id, message: message });
                                }
                            }
                            end();
                        });
                    return composite;
                };
                try { Object.defineProperty(sendMessage, "__ombreUserScripts", { value: true }); } catch (e) {}
                keep(tabs, "sendMessage", sendMessage);
                if (nativeConnect) keep(tabs, "connect", connect);
            }

    """# // not shown
}
